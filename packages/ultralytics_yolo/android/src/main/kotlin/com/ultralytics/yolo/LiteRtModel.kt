// Ultralytics 🚀 AGPL-3.0 License - https://ultralytics.com/license

package com.ultralytics.yolo

import android.util.Log
import com.google.ai.edge.litert.Accelerator
import com.google.ai.edge.litert.CompiledModel
import com.google.ai.edge.litert.TensorBuffer
import com.google.ai.edge.litert.TensorType
import kotlin.math.roundToInt
import kotlin.math.sqrt

/**
 * Wraps a LiteRT 2.x [CompiledModel] behind a simple float-in / float-out API so the predictors don't deal with
 * [TensorBuffer]s or the accelerator framework directly.
 *
 * Accelerator ladder: GPU first (the CL/GL accelerator bundled with `litert`; profiled at ~4.7ms/inf for a non-end2end
 * fp16 YOLO26 on a Galaxy S26 GPU vs ~29ms CPU), falling back to CPU when the GPU can't compile the model (e.g. int8 or
 * end2end graphs). Unlike the old `Interpreter`+`GpuDelegate`, `CompiledModel` compiles the whole graph for one
 * accelerator, so a model either runs fully on GPU or fully on CPU - no per-op fragmentation.
 *
 * Input tensor name is `images` for legacy onnx2tf exports and `args_0` for litert-torch (`format=litert`) exports;
 * outputs can be `output_0`, `output_1`, ... for litert-torch, `output0`, `output1`, ... for current Ultralytics
 * TFLite exports, or `Identity`, `Identity_1`, ... for legacy onnx2tf.
 *
 * Input layout is detected from the input tensor shape: legacy onnx2tf exports are NHWC `[1,H,W,3]`, while
 * `format=litert` (litert-torch) exports are NCHW `[1,3,H,W]`. [inputDims] is always reported in the NHWC convention so
 * predictors stay layout-agnostic (matching [OrtQnnModel]); [inputUsesNchw] tells them when to write CHW directly.
 */
class LiteRtModel(
    private val context: android.content.Context,
    modelPath: String,
    useGpu: Boolean,
    private val tag: String,
) : InferenceModel {
    private data class PreparedModel(
        val model: CompiledModel,
        val inputBuffers: List<TensorBuffer>,
        val outputBuffers: List<TensorBuffer>,
        val inputDims: IntArray,
        val nchw: Boolean,
        val outputElementCounts: IntArray,
        val outputDims: List<IntArray>,
        val outputTypes: List<TensorType.ElementType?>,
        val inputQuant: TensorQuantInfo?,
        val outputQuants: List<TensorQuantInfo?>,
    )

    private val model: CompiledModel
    private val inputBuffers: List<TensorBuffer>
    private val outputBuffers: List<TensorBuffer>
    private val outputTypes: List<TensorType.ElementType?>
    private val inputQuant: TensorQuantInfo?
    private val outputQuants: List<TensorQuantInfo?>
    private var int8Scratch: ByteArray? = null

    /** True when the model input is NCHW `[1,3,H,W]` (litert-torch) rather than NHWC `[1,H,W,3]` (legacy onnx2tf). */
    override val inputUsesNchw: Boolean

    /** Accelerator actually in use after the ladder resolves: "GPU" or "CPU". */
    override val accelerator: String

    /**
     * Input tensor dimensions in NHWC convention, e.g. [1, 640, 640, 3], regardless of the model's native layout (NCHW
     * litert-torch shapes are reported transposed). Model load fails if the input shape can't be read by name.
     */
    override val inputDims: IntArray

    /** Float element count of each output buffer, in order. */
    override val outputElementCounts: IntArray

    /** Output tensor dimensions, in order (e.g. [[1, 84, 8400]] for detect). Empty entries if a name doesn't resolve. */
    override val outputDims: List<IntArray>

    init {
        var prepared: PreparedModel? = null
        var acc = "CPU"
        if (useGpu) {
            try {
                prepared = prepareModel(modelPath, Accelerator.GPU)
                acc = "GPU"
            } catch (e: Throwable) {
                Log.w(tag, "GPU accelerator could not run model, falling back to CPU: ${e.message}")
            }
        }
        if (prepared == null) {
            prepared = prepareModel(modelPath, Accelerator.CPU)
            acc = "CPU"
        }
        model = prepared.model
        accelerator = acc

        inputBuffers = prepared.inputBuffers
        outputBuffers = prepared.outputBuffers
        inputDims = prepared.inputDims
        inputUsesNchw = prepared.nchw
        outputElementCounts = prepared.outputElementCounts
        outputDims = prepared.outputDims
        outputTypes = prepared.outputTypes
        inputQuant = prepared.inputQuant
        outputQuants = prepared.outputQuants

        Log.i(
            tag,
            "LiteRT compiled on $acc; inputDims=${inputDims.toList()} " +
                "outputDims=${outputDims.map { it.toList() }} outputCounts=${outputElementCounts.toList()} " +
                "int8Input=${inputQuant?.isInt8 == true}",
        )
    }

    private fun prepareModel(modelPath: String, accelerator: Accelerator): PreparedModel {
        val quantInfo = TfliteQuantReader.read(context, modelPath)
        val inQuant = quantInfo?.inputs?.firstOrNull()
        val outQuants = quantInfo?.outputs ?: emptyList()

        val options = CompiledModel.Options(accelerator)
        if (accelerator == Accelerator.GPU) {
            // Serialize compiled GPU programs so subsequent model opens skip CL compilation entirely.
            options.gpuOptions = CompiledModel.GpuOptions(
                serializationDir = context.codeCacheDir.absolutePath,
                modelCacheKey = "${java.io.File(modelPath).name}_${java.io.File(modelPath).length()}",
                serializeProgramCache = true,
            )
        } else {
            options.cpuOptions = CompiledModel.CpuOptions(
                numThreads = Runtime.getRuntime().availableProcessors().coerceIn(1, 4),
            )
        }
        val compiled = CompiledModel.create(modelPath, options)
        val inputs: List<TensorBuffer>
        val outputs: List<TensorBuffer>
        try {
            inputs = compiled.createInputBuffers()
            outputs = compiled.createOutputBuffers()
        } catch (e: Throwable) {
            runCatching { compiled.close() }
            throw e
        }

        try {
            // Read the input shape by name or FlatBuffer metadata fallback.
            val nativeDims = sequenceOf("images", "args_0", "input", "input_1", "serving_default_input", "serving_default_images:0")
                .firstNotNullOfOrNull { name ->
                    try {
                        compiled.getInputTensorType(inputName = name).layout?.dimensions?.toIntArray()?.takeIf { it.isNotEmpty() }
                    } catch (e: Throwable) {
                        null
                    }
                } ?: inQuant?.shape?.takeIf { it.isNotEmpty() } ?: run {
                    val count = if (inQuant?.isInt8 == true) inputs[0].readInt8().size else inputs[0].readFloat().size
                    val side = if (count > 0 && count % 3 == 0) sqrt((count / 3).toDouble()).roundToInt() else 0
                    if (side > 0 && side * side * 3 == count) {
                        Log.w(tag, "Input tensor name not recognized; assuming NHWC [1, $side, $side, 3] from buffer size $count.")
                        intArrayOf(1, side, side, 3)
                    } else {
                        throw IllegalStateException(
                            "Could not read LiteRT input tensor shape: unrecognized input name and buffer size $count is not a square 3-channel image."
                        )
                    }
                }
            // litert-torch exports are NCHW [1,3,H,W]; legacy onnx2tf exports are NHWC [1,H,W,3]. Detect from the shape
            // and report NHWC to predictors either way so they stay layout-agnostic.
            val nchw = nativeDims.size >= 4 && nativeDims[1] == 3 && nativeDims.last() != 3
            val dims = if (nchw) intArrayOf(nativeDims[0], nativeDims[2], nativeDims[3], 3) else nativeDims

            val inputElements = if (dims.isNotEmpty()) dims.fold(1) { a, b -> a * b } else 0
            if (inputElements > 0) {
                if (inQuant?.isInt8 == true) {
                    val zpByte = (inQuant.zeroPoint ?: 0).coerceIn(-128, 127).toByte()
                    inputs[0].writeInt8(ByteArray(inputElements) { zpByte })
                } else {
                    inputs[0].writeFloat(FloatArray(inputElements))
                }
                compiled.run(inputs, outputs)
            }
            val outputTensorTypes = List(outputs.size) { i ->
                val legacyName = if (i == 0) "Identity" else "Identity_$i"
                sequenceOf("output_$i", "output$i", "PartitionedCall:$i", legacyName).firstNotNullOfOrNull { name ->
                    try {
                        compiled.getOutputTensorType(outputName = name)
                    } catch (e: Throwable) {
                        null
                    }
                }
            }
            val outputShapes = List(outputs.size) { i ->
                outputTensorTypes[i]?.layout?.dimensions?.toIntArray()?.takeIf { it.isNotEmpty() }
                    ?: outQuants.getOrNull(i)?.shape
                    ?: IntArray(0)
            }
            val types = List(outputs.size) { i ->
                outputTensorTypes[i]?.elementType ?: if (outQuants.getOrNull(i)?.isInt8 == true) TensorType.ElementType.INT8 else null
            }
            val outQuantList = List(outputs.size) { i -> outQuants.getOrNull(i) }
            val elementCounts = IntArray(outputs.size) { i ->
                readAsFloats(outputs[i], types[i], outQuantList[i]).size
            }
            return PreparedModel(compiled, inputs, outputs, dims, nchw, elementCounts, outputShapes, types, inQuant, outQuantList)
        } catch (e: Throwable) {
            closeBuffers(inputs, outputs)
            runCatching { compiled.close() }
            throw e
        }
    }

    /**
     * Run inference: write [input] floats (quantizing to INT8 when required by the model)
     * into the first input buffer, run, and return each output as a dequantized flat float array.
     */
    override fun run(input: FloatArray): List<FloatArray> {
        val qIn = inputQuant
        if (qIn != null && qIn.isInt8) {
            val scale = qIn.scale ?: (1f / 255f)
            val invScale = 1f / scale
            val zp = qIn.zeroPoint ?: -128
            val buf = int8Scratch?.takeIf { it.size == input.size } ?: ByteArray(input.size).also { int8Scratch = it }
            for (i in input.indices) {
                buf[i] = (input[i] * invScale + zp).roundToInt().coerceIn(-128, 127).toByte()
            }
            inputBuffers[0].writeInt8(buf)
        } else {
            inputBuffers[0].writeFloat(input)
        }
        model.run(inputBuffers, outputBuffers)
        return List(outputBuffers.size) { i ->
            readAsFloats(outputBuffers[i], outputTypes[i], outputQuants.getOrNull(i))
        }
    }

    /**
     * Read a tensor buffer as floats; quantized INT8 outputs are affine-dequantized
     * using `(q - zeroPoint) * scale` when quantization metadata is available.
     */
    private fun readAsFloats(
        buffer: TensorBuffer,
        type: TensorType.ElementType?,
        quant: TensorQuantInfo?,
    ): FloatArray = when {
        type == TensorType.ElementType.INT -> buffer.readInt().let { v -> FloatArray(v.size) { v[it].toFloat() } }
        type == TensorType.ElementType.INT8 || quant?.isInt8 == true -> {
            val bytes = buffer.readInt8()
            val scale = quant?.scale
            if (scale != null) {
                val zp = quant.zeroPoint ?: 0
                FloatArray(bytes.size) { i -> (bytes[i].toInt() - zp) * scale }
            } else {
                widenToFloats(bytes)
            }
        }
        type == TensorType.ElementType.INT64 -> buffer.readLong().let { v -> FloatArray(v.size) { v[it].toFloat() } }
        else -> buffer.readFloat()
    }

    override fun close() {
        closeBuffers(inputBuffers, outputBuffers)
        try {
            model.close()
        } catch (_: Throwable) {
            // best-effort
        }
    }

    private fun closeBuffers(inputs: List<TensorBuffer>, outputs: List<TensorBuffer>) {
        for (buffer in inputs) {
            try {
                buffer.close()
            } catch (_: Throwable) {
                // best-effort
            }
        }
        for (buffer in outputs) {
            try {
                buffer.close()
            } catch (_: Throwable) {
                // best-effort
            }
        }
    }
}
