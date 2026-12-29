/// Display choices and playback must use the same indices into VideoLines.options().
public enum MovieLines {
  public struct Choice: Sendable {
    let index: Int
    let label: String

    public init(index: Int, label: String) {
      self.index = index
      self.label = label
    }
  }

  /// Live mirrors can each expand into a full set of HLS qualities. Keep the
  /// first position of each label, representing it by the active or preferred line.
  public static func menuIndices(in lines: [VideoLine], selected: Int?, live: Bool) -> [Int] {
    guard live else { return Array(lines.indices) }
    var rows: [Int] = []
    var positions: [String: Int] = [:]
    for (index, line) in lines.enumerated() {
      if let position = positions[line.label] {
        let previous = rows[position]
        if index == selected || (previous != selected && line.preferred && !lines[previous].preferred) {
          rows[position] = index
        }
      } else {
        if !line.label.isEmpty { positions[line.label] = rows.count }
        rows.append(index)
      }
    }
    return rows
  }

  /// A fresh playlist may have lost a mirror or changed its order.
  public static func resolve(_ choice: Choice?, in lines: [VideoLine]) -> Int? {
    if let choice {
      if lines.indices.contains(choice.index), lines[choice.index].label == choice.label {
        return choice.index
      }
      if let match = lines.firstIndex(where: { $0.label == choice.label }) { return match }
    }
    return lines.firstIndex(where: { $0.preferred }) ?? lines.indices.first
  }

  /// A manual retry can still reach the hidden mirrors at the same quality.
  public static func nextMirror(in lines: [VideoLine], after index: Int) -> Choice? {
    guard lines.indices.contains(index), !lines[index].label.isEmpty else { return nil }
    let label = lines[index].label
    let matches = lines.indices.filter { $0 != index && lines[$0].label == label }
    guard let next = matches.first(where: { $0 > index }) ?? matches.first else { return nil }
    return Choice(index: next, label: label)
  }
}
