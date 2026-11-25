import Foundation
import MLX
import MLXUtilsLibrary

/// The CPU implementation is safe when iOS has revoked background Metal access.
public enum EnglishFallbackBackend {
  case cpu
  case mlx
}

final class EnglishFallbackNetwork {
  private enum Model {
    case cpu(BARTCPUModel)
    case mlx(BARTModel)
  }

  static let unknownTokenId = 3
  
  private let configuration: BARTConfig
  var backend: EnglishFallbackBackend = .cpu
  private let weightsURL: URL
  private lazy var model: Model = {
    switch backend {
    case .cpu: return .cpu(try! BARTCPUModel(configuration: configuration, weightsURL: weightsURL))
    case .mlx: return .mlx(BARTModel(config: configuration, weights: try! MLX.loadArrays(url: weightsURL)))
    }
  }()
  private let graphemeToToken: [Character: Int]
  private let tokenToPhoneme: [Int: Character]

    
  init(british: Bool) {
    configuration = EnglishFallbackNetwork.loadConfig(british: british)!
    let name = british ? "gb_bart" : "us_bart"
    weightsURL = Bundle.module.url(forResource: name, withExtension: "safetensors", subdirectory: "Resources")!

    var graphemeDict: [Character: Int] = [:]
    for (index, grapheme) in configuration.graphemeChars.enumerated() {
      graphemeDict[grapheme] = index
    }
    self.graphemeToToken = graphemeDict

    var phonemeDict: [Int: Character] = [:]
    for (index, phoneme) in configuration.phonemeChars.enumerated() {
       phonemeDict[index] = phoneme
    }
    self.tokenToPhoneme = phonemeDict    
  }
  
  private func graphemesToTokens(_ graphemes: String) -> [Int] {
    var tokens: [Int] = [configuration.bosTokenId]
    
    for char in graphemes {
      if let tokenId = graphemeToToken[char] {
        tokens.append(Int(tokenId))
      } else {
        tokens.append(EnglishFallbackNetwork.unknownTokenId)
      }
    }
    
    tokens.append(configuration.eosTokenId)
    return tokens
  }
      
  private func tokensToPhonemes(_ tokens: [Int]) -> String {
    var phonemes = ""
    
    for token in tokens {
      if token > EnglishFallbackNetwork.unknownTokenId {
        if let phoneme = tokenToPhoneme[Int(token)] {
          phonemes += String(phoneme)
        }
      }
    }
    
    return phonemes
  }
  
  func callAsFunction(_ word: MToken) -> (phoneme: String, rating: Int) {
    // Reserve both sequence markers in the 64-position learned embedding table.
    let length = configuration.maxPositionEmbeddings - 2
    let letters = Array(word.text)
    var output = ""
    for start in stride(from: 0, to: letters.count, by: length) {
      let part = String(letters[start..<min(start + length, letters.count)])
      let ids = graphemesToTokens(part)
      switch model {
      case .cpu(let cpu):
        output += tokensToPhonemes(cpu.generate(ids))
      case .mlx(let mlx):
        let input = MLXArray(ids).reshaped([1, ids.count])
        output += tokensToPhonemes(mlx.generate(inputIds: input).asArray(Int.self))
      }
    }
    return (output, 1)
  }

  private static func loadConfig(british: Bool) -> BARTConfig? {
    let fileName = "\(british ? "gb" : "us")_bart_config"
    
    
    guard let url = Bundle.module.url(forResource: fileName, withExtension: "json", subdirectory: "Resources"),
          let data = try? Data(contentsOf: url),
          let config = try? JSONDecoder().decode(BARTConfig.self, from: data) else {
        return nil
    }
    return config
  }
  
}
