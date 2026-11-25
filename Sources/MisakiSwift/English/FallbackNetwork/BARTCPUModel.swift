import Accelerate
import Foundation

/// Greedy inference for the bundled, single-head English BART checkpoints.
/// All operations use CPU memory so a new word can be pronounced after an iPhone locks.
final class BARTCPUModel {
  private struct Matrix {
    let rows: Int
    let columns: Int
    var values: [Float]

    func multiplied(by other: Matrix, transposingOther: Bool = false, scale: Float = 1) -> Matrix {
      let width = transposingOther ? other.rows : other.columns
      precondition(columns == (transposingOther ? other.columns : other.rows))
      var result = [Float](repeating: 0, count: rows * width)
      cblas_sgemm(CblasRowMajor, CblasNoTrans, transposingOther ? CblasTrans : CblasNoTrans,
                  Int32(rows), Int32(width), Int32(columns), scale, values, Int32(columns),
                  other.values, Int32(other.columns), 0, &result, Int32(width))
      return Matrix(rows: rows, columns: width, values: result)
    }

    mutating func addBias(_ bias: Matrix) {
      precondition(bias.values.count == columns)
      for row in 0..<rows {
        for column in 0..<columns { values[row * columns + column] += bias.values[column] }
      }
    }
  }

  private let config: BARTConfig
  private let weights: [String: Matrix]

  init(configuration: BARTConfig, weightsURL: URL) throws {
    guard configuration.encoderAttentionHeads == 1, configuration.decoderAttentionHeads == 1 else {
      throw CocoaError(.featureUnsupported)
    }
    config = configuration
    weights = try Self.readWeights(weightsURL)
  }

  /// The bundled safetensors are little-endian, row-major float32 arrays.
  private static func readWeights(_ url: URL) throws -> [String: Matrix] {
    let data = try Data(contentsOf: url, options: .mappedIfSafe)
    guard data.count >= 8 else { throw CocoaError(.fileReadCorruptFile) }
    let size = data.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
    guard size <= UInt64(data.count - 8) else { throw CocoaError(.fileReadCorruptFile) }
    let start = 8 + Int(size)
    guard let header = try JSONSerialization.jsonObject(with: data[8..<start]) as? [String: Any] else {
      throw CocoaError(.fileReadCorruptFile)
    }
    var matrices: [String: Matrix] = [:]
    for (name, item) in header where name != "__metadata__" {
      guard let descriptor = item as? [String: Any], descriptor["dtype"] as? String == "F32",
            let shape = descriptor["shape"] as? [Int], (1...2).contains(shape.count),
            let columns = shape.last, columns > 0,
            let bounds = descriptor["data_offsets"] as? [Int], bounds.count == 2,
            bounds[0] >= 0, bounds[1] >= bounds[0], bounds[1] <= data.count - start else {
        throw CocoaError(.fileReadCorruptFile)
      }
      let rows = shape.count == 1 ? 1 : shape[0]
      let byteCount = bounds[1] - bounds[0]
      guard rows > 0, byteCount.isMultiple(of: 4), (byteCount / 4).isMultiple(of: columns),
            rows == byteCount / 4 / columns else { throw CocoaError(.fileReadCorruptFile) }
      var values = [Float](repeating: 0, count: byteCount / 4)
      _ = values.withUnsafeMutableBytes {
        data.copyBytes(to: $0, from: (start + bounds[0])..<(start + bounds[1]))
      }
      matrices[name] = Matrix(rows: rows, columns: columns, values: values)
    }
    return matrices
  }

  private func linear(_ input: Matrix, _ name: String) -> Matrix {
    var result = input.multiplied(by: weights[name + ".weight"]!, transposingOther: true)
    if let bias = weights[name + ".bias"] { result.addBias(bias) }
    return result
  }

  private func normalize(_ input: Matrix, _ name: String, residual: Matrix? = nil) -> Matrix {
    var result = input
    let weight = weights[name + ".weight"]!.values
    let bias = weights[name + ".bias"]!.values
    let width = input.columns
    for row in 0..<input.rows {
      let base = row * width
      var mean: Float = 0
      for column in 0..<width {
        let i = base + column
        if let residual { result.values[i] += residual.values[i] }
        mean += result.values[i]
      }
      mean /= Float(width)
      var variance: Float = 0
      for i in base..<(base + width) {
        let centered = result.values[i] - mean
        variance += centered * centered
      }
      let inverse = 1 / sqrtf(variance / Float(width) + 0.00001)
      for column in 0..<width {
        let i = base + column
        result.values[i] = (result.values[i] - mean) * inverse * weight[column] + bias[column]
      }
    }
    return result
  }

  private func embed(_ ids: [Int], component: String) -> Matrix {
    let embeddings = weights["model.shared.weight"]!
    let positions = weights["model." + component + ".embed_positions.weight"]!
    let width = embeddings.columns
    var values = [Float](repeating: 0, count: ids.count * width)
    for (position, id) in ids.enumerated() {
      for column in 0..<width {
        values[position * width + column] = embeddings.values[id * width + column]
          + positions.values[(position + 2) * width + column]
      }
    }
    return normalize(Matrix(rows: ids.count, columns: width, values: values),
                     "model." + component + ".layernorm_embedding")
  }

  private func attention(_ input: Matrix, source: Matrix, name: String) -> Matrix {
    let query = linear(input, name + ".q_proj")
    let key = linear(source, name + ".k_proj")
    let value = linear(source, name + ".v_proj")
    var scores = query.multiplied(by: key, transposingOther: true, scale: 1 / sqrtf(Float(query.columns)))
    for row in 0..<scores.rows {
      let range = (row * scores.columns)..<((row + 1) * scores.columns)
      let maximum = scores.values[range].max()!
      var sum: Float = 0
      for i in range {
        scores.values[i] = expf(scores.values[i] - maximum)
        sum += scores.values[i]
      }
      for i in range { scores.values[i] /= sum }
    }
    return linear(scores.multiplied(by: value), name + ".out_proj")
  }

  private func layer(_ input: Matrix, name: String, encoder: Matrix? = nil) -> Matrix {
    var hidden = normalize(attention(input, source: input, name: name + ".self_attn"),
                           name + ".self_attn_layer_norm", residual: input)
    if let encoder {
      hidden = normalize(attention(hidden, source: encoder, name: name + ".encoder_attn"),
                         name + ".encoder_attn_layer_norm", residual: hidden)
    }
    var activated = linear(hidden, name + ".fc1")
    for i in activated.values.indices {
      let x = activated.values[i]
      activated.values[i] = 0.5 * x * (1 + erff(x * 0.70710678))
    }
    return normalize(linear(activated, name + ".fc2"), name + ".final_layer_norm", residual: hidden)
  }

  func generate(_ input: [Int]) -> [Int] {
    var encoder = embed(input, component: "encoder")
    for i in 0..<config.encoderLayers { encoder = layer(encoder, name: "model.encoder.layers." + String(i)) }
    var ids = [config.bosTokenId]
    // The original decoder predicts from the entire prefix without a causal mask.
    for _ in 0..<49 {
      var decoder = embed(ids, component: "decoder")
      for i in 0..<config.decoderLayers { decoder = layer(decoder, name: "model.decoder.layers." + String(i), encoder: encoder) }
      let last = Matrix(rows: 1, columns: decoder.columns, values: Array(decoder.values.suffix(decoder.columns)))
      var logits = last.multiplied(by: weights["model.shared.weight"]!, transposingOther: true)
      logits.addBias(weights["final_logits_bias"]!)
      var best = 0
      for i in 1..<logits.columns where logits.values[i] > logits.values[best] { best = i }
      if best == config.eosTokenId { break }
      ids.append(best)
    }
    return Array(ids.dropFirst())
  }
}
