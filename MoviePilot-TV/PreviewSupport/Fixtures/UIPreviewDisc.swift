#if DEBUG
  import Foundation

  /// MoviePilot 文件管理看到的电影目录，里面有几张蓝光原盘。只用来看「查找蓝光原盘」的结果，盘里的内容不能播放。
  nonisolated enum UIPreviewDisc {
    typealias JSON = [String: Any]

    /// 《沙丘2》两张盘，《星际穿越》一张，《盗梦空间》两张；后面两部不在媒体库里。
    private static let discs = [
      "/media/movie/沙丘2 (2024) {tmdbid=693134} 2160p UHD Blu-ray", "/media/movie/沙丘2 (2024) {tmdbid=693134} 1080p Blu-ray",
      "/media/movie/星际穿越 (2014) {tmdbid=157336} 2160p UHD Blu-ray",
      "/media/movie/盗梦空间 (2010) {tmdbid=27205} 2160p UHD Blu-ray", "/media/movie/盗梦空间 (2010) {tmdbid=27205} 1080p Blu-ray",
    ]
    private static let contents = [
      "BDMV/index.bdmv": 312, "BDMV/MovieObject.bdmv": 2_048, "BDMV/PLAYLIST/00800.mpls": 1_434, "BDMV/CLIPINF/00800.clpi": 52_260,
      "BDMV/STREAM/00800.m2ts": 71_300_000_000,
    ]

    /// 目录里的下一层，格式同 `/storage/list`。没有的目录回空列表。
    static func list(_ body: Data) -> [JSON] {
      let request = try? JSONSerialization.jsonObject(with: body) as? JSON
      var folder = request?["path"] as? String ?? "/"
      if !folder.hasSuffix("/") { folder += "/" }
      let files = discs.flatMap { disc in contents.map { (path: "\(disc)/\($0.key)", size: $0.value) } }
      var names: Set<String> = []
      return files.compactMap { file -> JSON? in
        guard file.path.hasPrefix(folder) else { return nil }
        let rest = file.path.dropFirst(folder.count).split(separator: "/")
        guard let name = rest.first.map(String.init), names.insert(name).inserted else { return nil }
        let isFolder = rest.count > 1
        return [
          "storage": "local", "type": isFolder ? "dir" : "file", "path": folder + name + (isFolder ? "/" : ""), "name": name,
          "size": isFolder ? NSNull() : file.size as Any, "modify_time": 1_760_000_000,
        ]
      }
    }
  }
#endif
