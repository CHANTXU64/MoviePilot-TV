#if DEBUG
  import SwiftUI

  /// 预览 App 的根：场景目录，选中后整个换成那个场景的真实 App。
  /// 场景里和平时一样操作；按电视按钮回主屏，再打开就回到目录。
  struct UIPreviewRoot: View {
    @State private var stage: UIPreviewStage?
    @State private var failure: String?
    @State private var lastSceneID: String?
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
      ZStack {
        if let stage {
          UIPreviewStageView(stage: stage).id(ObjectIdentifier(stage))
        } else if UIPreviewMode.launchSceneID == nil || failure != nil {
          UIPreviewCatalogView(failure: failure, lastSceneID: lastSceneID, onSelect: { open($0) })
        }
      }
      .task {
        UIPreviewReport.writeCatalog(UIPreviewScene.catalog.map { ["id": $0.id, "group": $0.group.rawValue, "title": $0.title, "chapter": $0.chapter] })
        // tvOS 18 关掉全屏面板后会再走一次这里。
        guard stage == nil, let id = UIPreviewMode.launchSceneID else { return }
        guard let scene = UIPreviewScene.catalog.first(where: { $0.id == id }) else {
          failure = "没有这个场景：\(id)"
          UIPreviewReport.problem("没有这个场景：\(id)")
          return
        }
        open(scene)
      }
      .onChange(of: scenePhase) { _, phase in
        guard phase == .background, UIPreviewMode.launchSceneID == nil else { return }
        stage?.close()
        stage = nil
      }
    }

    private func open(_ scene: UIPreviewScene) {
      lastSceneID = scene.id
      UIPreviewReport.begin(scene.id)
      Task {
        do {
          stage = try await UIPreviewStage(scene)
          failure = nil
        } catch {
          failure = "\(scene.title) 打不开：\(error.localizedDescription)"
          UIPreviewReport.problem("打不开：\(error)")
        }
      }
    }
  }

  private struct UIPreviewCatalogView: View {
    let failure: String?
    let lastSceneID: String?
    let onSelect: (UIPreviewScene) -> Void
    @FocusState private var focusedID: String?

    var body: some View {
      NavigationStack {
        List {
          if let failure { Text(failure).foregroundStyle(.red) }
          ForEach(UIPreviewScene.Group.allCases, id: \.self) { group in
            Section(group.rawValue) {
              ForEach(UIPreviewScene.catalog.filter { $0.group == group }) { scene in
                Button {
                  onSelect(scene)
                } label: {
                  LabeledContent(scene.title, value: scene.id)
                }
                .focused($focusedID, equals: scene.id)
              }
            }
          }
        }
        .navigationTitle("UI 预览")
        .defaultFocus($focusedID, lastSceneID)
      }
    }
  }
#endif
