import Foundation

/// 同时探测多个候选，按给定顺序优先：排在前面的连通即用；后面的先连通时，再给前面仍在探测的候选一段宽限，
/// 到时取已连通里最靠前的。全部失败时返回各候选的错误。
nonisolated enum PreferredReachability {
  struct Failures: Error {
    let errors: [any Error]
  }

  private enum ProbeState {
    case pending
    case reachable
    case failed(any Error)
  }

  private enum Event: Sendable {
    case probed(Int, (any Error)?)
    case graceElapsed
  }

  static func first<Candidate: Sendable>(
    of candidates: [Candidate], grace: Duration,
    probe: @escaping @Sendable (Candidate) async throws -> Void
  ) async -> Result<Candidate, Failures> {
    await withTaskGroup(of: Event.self) { group in
      for (index, candidate) in candidates.enumerated() {
        group.addTask {
          do {
            try await probe(candidate)
            return .probed(index, nil)
          } catch {
            return .probed(index, error)
          }
        }
      }
      var states = [ProbeState](repeating: .pending, count: candidates.count)
      var isGraceStarted = false
      var isGraceElapsed = false
      while let event = await group.next() {
        switch event {
        case .probed(let index, .none): states[index] = .reachable
        case .probed(let index, .some(let error)): states[index] = .failed(error)
        case .graceElapsed: isGraceElapsed = true
        }
        var waitsForEarlier = false
        scan: for (index, state) in states.enumerated() {
          switch state {
          case .pending:
            waitsForEarlier = true
          case .failed:
            continue
          case .reachable:
            if !waitsForEarlier || isGraceElapsed {
              group.cancelAll()
              return .success(candidates[index])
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
            guard case .failed(let error) = $0 else { return nil }
            return error
          }))
    }
  }
}
