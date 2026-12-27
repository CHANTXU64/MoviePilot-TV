import Foundation

/// 同时探测多个候选，按给定顺序优先：排在前面的连通即用；后面的先连通时，再给前面仍在探测的候选一段宽限，
/// 到时取已连通里最靠前的。全部失败时返回各候选的错误。
nonisolated enum PreferredReachability {
  struct Failures: Error {
    let errors: [any Error]
  }

  private enum Event<Value: Sendable>: Sendable {
    case probed(Int, Result<Value, any Error>)
    case graceElapsed
  }

  /// 返回胜出候选的探测结果，确保地址和它返回的服务器身份一起交付。
  static func first<Candidate: Sendable, Value: Sendable>(
    of candidates: [Candidate], grace: Duration,
    probe: @escaping @Sendable (Candidate) async throws -> Value
  ) async -> Result<Value, Failures> {
    await withTaskGroup(of: Event<Value>.self) { group in
      for (index, candidate) in candidates.enumerated() {
        group.addTask {
          do {
            return .probed(index, .success(try await probe(candidate)))
          } catch {
            return .probed(index, .failure(error))
          }
        }
      }
      var states = [Result<Value, any Error>?](repeating: nil, count: candidates.count)
      var isGraceStarted = false
      var isGraceElapsed = false
      while let event = await group.next() {
        switch event {
        case .probed(let index, let result): states[index] = result
        case .graceElapsed: isGraceElapsed = true
        }
        var waitsForEarlier = false
        scan: for state in states {
          switch state {
          case nil:
            waitsForEarlier = true
          case .failure?:
            continue
          case .success(let value)?:
            if !waitsForEarlier || isGraceElapsed {
              group.cancelAll()
              return .success(value)
            }
            if !isGraceStarted {
              isGraceStarted = true
              group.addTask {
                try? await Task.sleep(for: grace)
                return .graceElapsed
              }
            }
            break scan
          }
        }
      }
      return .failure(
        Failures(
          errors: states.compactMap {
            guard case .failure(let error)? = $0 else { return nil }
            return error
          }))
    }
  }
}
