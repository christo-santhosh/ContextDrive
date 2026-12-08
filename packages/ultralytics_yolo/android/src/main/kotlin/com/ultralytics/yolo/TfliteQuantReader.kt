package com.ultralytics.yolo

import android.content.Context
import java.nio.ByteBuffer
import java.nio.ByteOrder

internal data class TensorQuantInfo(
    val tensorTypeByte: Int,
    val scale: Float?,
    val zeroPoint: Int?,
    val shape: IntArray,
) {
    val isInt8: Boolean get() = tensorTypeByte == 9 // TFLite TensorType.INT8
    val isUInt8: Boolean get() = tensorTypeByte == 3 // TFLite TensorType.UINT8
}

internal data class ModelQuantInfo(
    val inputs: List<TensorQuantInfo>,
    val outputs: List<TensorQuantInfo>,
)

/**
 * Lightweight zero-dependency TFLite FlatBuffer inspector that extracts exact
 * tensor types, shapes, and affine quantization parameters (scale, zeroPoint)
 * from subgraph[0] inputs and outputs.
 */
internal object TfliteQuantReader {
    fun read(context: Context, modelPath: String): ModelQuantInfo? = try {
        val raw = YOLOUtils.loadModelFile(context, modelPath)
        val buf = raw.duplicate().order(ByteOrder.LITTLE_ENDIAN)
        parse(buf)
    } catch (_: Throwable) {
        null
    }

    private fun parse(buf: ByteBuffer): ModelQuantInfo? {
        if (buf.limit() < 16) return null
        val root = buf.getInt(0)
        val subgraphsField = fieldOffset(buf, root, 2)
        if (subgraphsField == 0) return null
        val subgraphsVec = indirect(buf, subgraphsField)
        if (buf.getInt(subgraphsVec) <= 0) return null
        val sg = indirect(buf, subgraphsVec + 4)

        val tensorsField = fieldOffset(buf, sg, 0)
        val inputsField = fieldOffset(buf, sg, 1)
        val outputsField = fieldOffset(buf, sg, 2)
        if (tensorsField == 0 || inputsField == 0 || outputsField == 0) return null

        val tensorsVec = indirect(buf, tensorsField)
        val tensorCount = buf.getInt(tensorsVec)
        val inIndices = readIntVector(buf, indirect(buf, inputsField))
        val outIndices = readIntVector(buf, indirect(buf, outputsField))

        fun readTensor(idx: Int): TensorQuantInfo {
            if (idx < 0 || idx >= tensorCount) {
                return TensorQuantInfo(0, null, null, IntArray(0))
            }
            val t = indirect(buf, tensorsVec + 4 + 4 * idx)
            val shapeField = fieldOffset(buf, t, 0)
            val shape = if (shapeField != 0) readIntVector(buf, indirect(buf, shapeField)) else IntArray(0)
            val typeField = fieldOffset(buf, t, 1)
            val typeByte = if (typeField != 0) (buf.get(typeField).toInt() and 0xFF) else 0
            val quantField = fieldOffset(buf, t, 4)
            var scale: Float? = null
            var zeroPoint: Int? = null
            if (quantField != 0) {
                val q = indirect(buf, quantField)
                val scaleField = fieldOffset(buf, q, 2)
                if (scaleField != 0) {
                    val sv = indirect(buf, scaleField)
                    if (buf.getInt(sv) > 0) scale = buf.getFloat(sv + 4)
                }
                val zpField = fieldOffset(buf, q, 3)
                if (zpField != 0) {
                    val zv = indirect(buf, zpField)
                    if (buf.getInt(zv) > 0) zeroPoint = buf.getLong(zv + 4).toInt()
                }
            }
            return TensorQuantInfo(typeByte, scale, zeroPoint, shape)
        }

        return ModelQuantInfo(
            inputs = inIndices.map(::readTensor),
            outputs = outIndices.map(::readTensor),
        )
    }

    private fun fieldOffset(buf: ByteBuffer, table: Int, fieldIdx: Int): Int {
        val vtable = table - buf.getInt(table)
        val vlen = buf.getShort(vtable).toInt() and 0xFFFF
        val slot = 4 + 2 * fieldIdx
        if (slot >= vlen) return 0
        val rel = buf.getShort(vtable + slot).toInt() and 0xFFFF
        return if (rel != 0) table + rel else 0
    }

    private fun indirect(buf: ByteBuffer, offset: Int): Int = offset + buf.getInt(offset)

    private fun readIntVector(buf: ByteBuffer, vecOffset: Int): IntArray {
        val len = buf.getInt(vecOffset).coerceIn(0, 16)
        return IntArray(len) { i -> buf.getInt(vecOffset + 4 + 4 * i) }
    }
}
