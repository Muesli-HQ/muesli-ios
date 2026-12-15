import CryptoKit
import Foundation
import MLX
import MLXNN

/// FluidVoice Fluid Speech Pro, ported from the Mac app (itself adapted from
/// FluidVoice's MLX loader and parakeet-mlx 0.8.0). App only: it runs on the
/// GPU in the foreground and on the CPU in the background, where iOS blocks
/// GPU work. The engine actor serializes calls and owns the loaded weights.
final class FluidSpeechMLX: @unchecked Sendable {
  /// The files the graph below needs, with the SHA-256 of each weight file.
  static let hashes = [
    "config.json": "c79978692bc5c24bcbfa07032fa4ba75de3846b6cd86ee630673158671312b69",
    "model.8bit.safetensors": "2a09ae3033356b3acd9b782da5183f80609806169e10629dcc38bca766a98ca7",
    "clean-mode.safetensors": "2cb0b3db9a4458f32055cb38e14b9578409e674dc620d4b68afab58ef99afa4d",
  ]
  static let files: Set<String> = Set(hashes.keys).union(["LICENSE", "NOTICE"])

  enum LoadError: LocalizedError {
    case checksumMismatch(String)
    var errorDescription: String? {
      switch self {
      case .checksumMismatch(let file): "\(file) doesn't match Fluid Speech Pro. Download the model again."
      }
    }
  }

  private let weights: [String: MLXArray]
  private let adapter: [String: MLXArray]
  private let vocabulary: [String]
  private let frontend = FluidSpeechMel()

  init(directory: URL) throws {
    // The graph below targets this exact weight layout. Validate before indexing any tensor.
    for (name, hash) in Self.hashes {
      try Self.verify(directory.appendingPathComponent(name), sha256: hash)
    }
    struct Config: Decodable {
      struct Joint: Decodable { let vocabulary: [String] }
      let joint: Joint
    }
    vocabulary = try JSONDecoder().decode(
      Config.self, from: Data(contentsOf: directory.appendingPathComponent("config.json"))
    ).joint.vocabulary
    var base = try loadArrays(url: directory.appendingPathComponent("model.8bit.safetensors"))
    let clean = try loadArrays(url: directory.appendingPathComponent("clean-mode.safetensors"))
    let lstm = "decoder.prediction.dec_rnn.lstm.0"
    base[lstm + ".bias"] =
      base[lstm + ".bias"]!
      + matmul(base[lstm + ".Wx"]!.asType(.float32), clean["decoder_input"]!.asType(.float32))
    base["joint.pred.bias"] = base["joint.pred.bias"]! + clean["joint_hidden"]!.asType(.float32)
    for index in 0..<24 {
      for pointwise in ["pointwise_conv1", "pointwise_conv2"] {
        let name = "layers.\(index).conv." + pointwise
        let key = "encoder." + name + ".weight"
        let delta = matmul(
          clean[name + ".B"]!.asType(.float32) * 2, clean[name + ".A"]!.asType(.float32))
        base[key] = base[key]!.asType(.float32) + delta.reshaped(base[key]!.shape)
      }
    }
    weights = base.mapValues { $0.dtype == .uint32 ? $0 : $0.asType(.bfloat16) }
    adapter = Dictionary(
      uniqueKeysWithValues: clean.compactMap { key, tensor -> (String, MLXArray)? in
        guard key.hasSuffix(".A") || key.hasSuffix(".B"), !key.contains(".conv.") else {
          return nil
        }
        return (
          "encoder." + key,
          (key.hasSuffix(".B") ? tensor.asType(.float32) * 2 : tensor).asType(.bfloat16)
        )
      })
    try withError { eval(Array(weights.values) + Array(adapter.values)) }
  }

  private static func verify(_ url: URL, sha256 expected: String) throws {
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    var hash = SHA256()
    while let data = try file.read(upToCount: 4 * 1_024 * 1_024), !data.isEmpty {
      hash.update(data: data)
    }
    let actual = hash.finalize().map { String(format: "%02x", $0) }.joined()
    guard actual == expected else { throw LoadError.checksumMismatch(url.lastPathComponent) }
  }

  private func linear(_ x: MLXArray, _ name: String) -> MLXArray {
    var y = quantizedMM(
      x, weights[name + ".weight"]!, scales: weights[name + ".scales"]!,
      biases: weights[name + ".biases"]!, transpose: true, groupSize: 64, bits: 8)
    if let bias = weights[name + ".bias"] { y = y + bias }
    if let a = adapter[name + ".A"], let b = adapter[name + ".B"] {
      y = y + matmul(matmul(x, a.T), b.T)
    }
    return y
  }

  private func norm(_ x: MLXArray, _ name: String) -> MLXArray {
    MLXFast.layerNorm(
      x, weight: weights[name + ".weight"], bias: weights[name + ".bias"], eps: 1e-5)
  }

  private func subsample(_ mel: MLXArray, valid: Int) -> MLXArray {
    let prefix = "encoder.pre_encode."
    var length = valid
    var x = mel.expandedDimensions(axis: -1)
    func mask(_ input: MLXArray) -> MLXArray {
      let validMask = (MLXArray(0..<input.dim(1)) .< length).reshaped(1, -1, 1, 1)
      return input * validMask.asType(input.dtype)
    }
    for (index, stride, groups) in [(0, 2, 1), (2, 2, 256), (3, 1, 1), (5, 2, 256), (6, 1, 1)] {
      let p = prefix + "conv.\(index)"
      x =
        conv2d(
          mask(x), weights[p + ".weight"]!, stride: .init(stride), padding: .init(stride - 1),
          groups: groups) + weights[p + ".bias"]!
      if stride == 2 { length = (length + 1) / 2 }
      if [0, 3, 6].contains(index) { x = maximum(x, 0) }
    }
    x = linear(mask(x).transposed(0, 1, 3, 2).reshaped(1, x.dim(1), -1), prefix + "out")
    let block = prefix + "fv_insert."
    let down = linear(norm(x, block + "ln"), block + "down")
    let mix =
      conv1d(down, weights[block + "mix.weight"]!, padding: 7, groups: 1024) + weights[
        block + "mix.bias"]!
    return (x + linear(gelu(mix), block + "up"))[0..., ..<length, 0...]
  }

  private func attention(_ x: MLXArray, position: MLXArray, prefix: String) -> MLXArray {
    let frames = x.dim(1)
    func heads(_ x: MLXArray) -> MLXArray { x.reshaped(1, -1, 8, 128) }
    let q = heads(linear(x, prefix + "linear_q"))
    let k = heads(linear(x, prefix + "linear_k")).transposed(0, 2, 1, 3)
    let v = heads(linear(x, prefix + "linear_v")).transposed(0, 2, 1, 3)
    let p = heads(linear(position, prefix + "linear_pos")).transposed(0, 2, 3, 1)
    let content = (q + weights[prefix + "pos_bias_u"]!).transposed(0, 2, 1, 3)
    let relative = (q + weights[prefix + "pos_bias_v"]!).transposed(0, 2, 1, 3)
    let scores = matmul(relative, p)
    let shift = concatenated(
      [MLXArray.zeros([1, 8, frames, 1], dtype: scores.dtype), scores], axis: -1
    )
    .reshaped(1, 8, 2 * frames, frames)[0..., 0..., 1..., 0...].reshaped(scores.shape)
    let scale = 1 / sqrt(Float(128))
    let out = MLXFast.scaledDotProductAttention(
      queries: content, keys: k, values: v, scale: scale,
      mask: .array(shift[0..., 0..., 0..., ..<frames] * scale))
    return linear(out.transposed(0, 2, 1, 3).reshaped(1, frames, 1024), prefix + "linear_out")
  }

  private func encode(_ samples: [Float]) throws -> MLXArray {
    let frames = samples.count / 160
    var x = subsample(frontend.features(samples, frames: frames), valid: frames)
    let count = x.dim(1)
    let steps = MLXArray(Array(stride(from: count - 1, through: 1 - count, by: -1))).asType(
      .float32
    ).reshaped(-1, 1)
    let frequencies = exp(
      MLXArray(Array(stride(from: 0, to: 1024, by: 2))).asType(.float32)
        * Float(-log(10000.0) / 1024))
    let angles = steps * frequencies
    let positions = stacked([sin(angles), cos(angles)], axis: -1).reshaped(1, -1, 1024).asType(
      x.dtype)
    for index in 0..<24 {
      try Task.checkCancellation()
      let p = "encoder.layers.\(index)."
      func feedForward(_ input: MLXArray, _ number: String) -> MLXArray {
        let n = norm(input, p + "norm_feed_forward" + number)
        let name = p + "feed_forward" + number
        return input + linear(silu(linear(n, name + ".linear1")), name + ".linear2") * 0.5
      }
      x = feedForward(x, "1")
      x = x + attention(norm(x, p + "norm_self_att"), position: positions, prefix: p + "self_attn.")
      let conv = p + "conv."
      let pointwise = conv1d(norm(x, p + "norm_conv"), weights[conv + "pointwise_conv1.weight"]!)
      var y = conv1d(
        glu(pointwise, axis: -1), weights[conv + "depthwise_conv.weight"]!, padding: 4, groups: 1024
      )
      let bn = conv + "batch_norm."
      y = (y - weights[bn + "running_mean"]!) * rsqrt(weights[bn + "running_var"]! + 1e-5)
      y = y * weights[bn + "weight"]! + weights[bn + "bias"]!
      x = x + conv1d(silu(y), weights[conv + "pointwise_conv2.weight"]!)
      x = norm(feedForward(x, "2"), p + "norm_out")
      // Submit several blocks together and surface GPU errors through dictation.
      if index % 6 == 5 { try withError { eval(x) } }
    }
    return x
  }

  func transcribe(samples: [Float]) throws -> String {
    guard samples.count >= 320 else { return "" }
    let features = try encode(samples)
    let encoded = linear(features, "joint.enc")
    var last: Int?
    var state: [(MLXArray, MLXArray)] = []
    var next: [(MLXArray, MLXArray)] = []
    var prediction: MLXArray?
    var frame = 0
    var symbols = 0
    var text = ""
    while frame < features.dim(1) {
      try Task.checkCancellation()
      if prediction == nil {
        var x =
          last.map { weights["decoder.prediction.embed.weight"]![$0].reshaped(1, 640) }
          ?? MLXArray.zeros([1, 640])
        next.removeAll(keepingCapacity: true)
        for layer in 0..<2 {
          let p = "decoder.prediction.dec_rnn.lstm.\(layer)."
          var gates = addMM(weights[p + "bias"]!, x, weights[p + "Wx"]!.T)
          if !state.isEmpty { gates = addMM(gates, state[layer].0, weights[p + "Wh"]!.T) }
          let g = split(gates, parts: 4, axis: -1)
          var cell = sigmoid(g[0]) * tanh(g[2])
          if !state.isEmpty { cell = cell + sigmoid(g[1]) * state[layer].1 }
          x = sigmoid(g[3]) * tanh(cell)
          next.append((x.asType(features.dtype), cell.asType(features.dtype)))
        }
        prediction = linear(x.asType(features.dtype), "joint.pred")
      }
      let joint = maximum(encoded[0, frame] + prediction!, 0)
      let logits = linear(joint, "joint.joint_net.2").reshaped(-1)
      let blank = vocabulary.count
      let decisions = stacked([logits[..<(blank + 1)].argMax(), logits[(blank + 1)...].argMax()])
      try withError { eval(decisions) }
      let ids = decisions.asArray(UInt32.self)
      let token = Int(ids[0])
      let duration = Int(ids[1])
      if token != blank {
        text += vocabulary[token]
        last = token
        state = next
        prediction = nil
      }
      symbols += 1
      frame += duration
      if duration > 0 {
        symbols = 0
      } else if symbols >= 10 {
        frame += 1
        symbols = 0
      }
    }
    return text.replacingOccurrences(of: "▁", with: " ")
      .replacingOccurrences(of: #"\s([.!?])"#, with: "$1", options: .regularExpression)
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }
}


/// NeMo's single-utterance frontend used by the FluidVoice checkpoint.
struct FluidSpeechMel {
  private let window: MLXArray
  private let filters: MLXArray

  init() {
    var hann = [Float](repeating: 0, count: 512)
    for i in 0..<400 { hann[i + 56] = Float(0.5 - 0.5 * cos(2 * .pi * Double(i) / 399)) }
    window = MLXArray(hann)
    let logStep = log(6.4) / 27
    let maxMel = 15 + log(8.0) / logStep
    let edges = (0..<130).map { index -> Double in
      let mel = Double(index) * maxMel / 129
      return mel < 15 ? mel * 200 / 3 : 1000 * exp(logStep * (mel - 15))
    }
    var weights = [Float](repeating: 0, count: 257 * 128)
    for bin in 0..<257 {
      let hz = Double(bin) * 16000 / 512
      for band in 0..<128 {
        let low = edges[band]
        let mid = edges[band + 1]
        let high = edges[band + 2]
        let triangle = Float(max(0, min((hz - low) / (mid - low), (high - hz) / (high - mid))))
        weights[bin * 128 + band] = Float(Double(triangle) * 2 / (high - low))
      }
    }
    filters = MLXArray(weights, [257, 128])
  }

  func features(_ samples: [Float], frames: Int) -> MLXArray {
    let audio = MLXArray(samples)
    let emphasized = concatenated([audio[..<1], audio[1...] - 0.97 * audio[..<(samples.count - 1)]])
    let signal = padded(emphasized, width: 256)
    let framed = asStrided(signal, [frames + 1, 512], strides: [160, 1])
    let power = abs(MLXFFT.rfft(framed * window)).square()
    let mel = log(matmul(power, filters) + Float(0x1p-24))
    let valid = mel[..<frames]
    let centered = valid - valid.mean(axis: 0)
    let std = sqrt(centered.square().sum(axis: 0) / Float(frames - 1)) + 1e-5
    return concatenated([centered / std, MLXArray.zeros([1, 128])]).expandedDimensions(axis: 0)
  }
}
