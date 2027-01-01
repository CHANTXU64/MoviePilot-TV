import Foundation

extension APIService {
  /// 同一 hash 可以存在于多个下载器。按打开面板时的实例和归属重新核对。
  func withDownloadTask<Result>(
    _ target: DownloadTaskTarget,
    operation: (DownloadTaskValues) async throws -> Result
  ) async throws -> Result {
    try await withVerifiedMutation(requiring: .downloadSettings, from: target.version) {
      let tasks = try await fetchDownloading(clientName: target.client.name)
      let current = try target.verify(tasks, access: accessPolicy)
      return try await operation(current)
    }
  }

  func updateDownloadTask(_ target: DownloadTaskTarget, patch: DownloadTaskPatch) async throws -> DownloadTaskReceipt {
    guard patch.downloader == target.client.name, !patch.operations.isEmpty else { throw APIError.invalidURL }
    let body = try await bearerRequest(
      endpoint: "/download/\(target.hash)", semantics: .mutation(method: "PATCH"),
      body: JSONEncoder().encode(patch), requiring: .downloadSettings)
    let response = try JSONDecoder().decode(ApiResponse<DownloadTaskReceipt>.self, from: body)
    if response.success == false, response.data == nil {
      throw APIError.serverMessage(response.localizedMessage ?? "下载器拒绝了修改。")
    }
    guard let receipt = response.data, receipt.hash.lowercased() == target.hash.lowercased(),
      receipt.downloader == patch.downloader, receipt.results.count == patch.operations.count,
      Set(receipt.results.map(\.operation)) == patch.operations,
      response.success == receipt.results.allSatisfy(\.success)
    else { throw APIError.invalidResponse("无法核实各项修改的结果，请检查下载任务。") }
    return receipt
  }

  func classifyDownloadTask(
    _ target: DownloadTaskTarget, request: DownloadClassificationRequest
  ) async throws -> DownloadClassification {
    guard accessPolicy.canManageDownloads, backendVersion.supportsReading(DownloadTaskTarget.minimumVersion),
      request.downloader == target.client.name else { throw BackendChanged.server }
    let body = try await bearerRequest(
      endpoint: "/download/\(target.hash)/classify-source",
      semantics: request.execute ? .mutation(method: "POST") : .queryPost,
      body: JSONEncoder().encode(request), requiring: request.execute ? .downloadSettings : .fixed)
    let response = try JSONDecoder().decode(ApiResponse<DownloadClassification>.self, from: body)
    if response.success == false {
      throw APIError.serverMessage(response.localizedMessage ?? "下载器无法归类此任务。")
    }
    guard response.success == true, let data = response.data,
      data.hash.lowercased() == target.hash.lowercased(), data.downloader == request.downloader,
      MediaIdentifier.normalizedString(data.current_save_path) != nil,
      MediaIdentifier.normalizedString(data.target_save_path) != nil,
      data.changed == (data.current_save_path != data.target_save_path || data.rename_required),
      !data.rename_required || (request.smart_rename && data.proposed_root_name != nil && data.current_root_name != nil),
      request.execute == data.executed,
      data.renamed == (request.execute && data.rename_required),
      data.relocated == (request.execute && data.current_save_path != data.target_save_path),
      !request.execute || (data.changed && data.current_save_path == request.expected_current_path
        && data.target_save_path == request.expected_target_path && data.current_content_path == request.expected_content_path
        && data.proposed_root_name == request.expected_root_name)
    else { throw APIError.invalidResponse("无法核实归类结果，请检查下载任务。") }
    return data
  }
}
