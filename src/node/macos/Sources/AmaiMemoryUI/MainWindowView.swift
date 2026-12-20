import AmaiModels
import SwiftUI

/// Amai 主窗口：没有侧栏，窗口顶部中央一个三段的导航——活动、记忆、屏幕记录。
///
/// 三个页面对应三层信息：
/// - **活动**（`ActivityDayView`）：你做了什么；
/// - **记忆**（`MemoryPageView`）：Amai 从你的活动里了解到了什么；
/// - **屏幕记录**（`ScreenHistoryView`）：Amai 实际看到了什么。
///
/// 工具栏只有一层：中间是导航，右侧是当前页面的一两个操作、"更多"菜单（导出、删除时间段）与搜索框。
/// 三个页面同一种排版（`MainWindowStyle.swift`）：浅灰的底一直铺到工具栏下面，内容是同宽的一栏卡片。
/// 详情在右侧的 Inspector 里，点开才出现。数据都来自主数据库，不读 Markdown 记忆。
public struct MainWindowView: View {
    @Bindable var model: MainWindowModel

    public init(model: MainWindowModel) {
        self.model = model
    }

    public var body: some View {
        page
            .frame(minWidth: 760, minHeight: 520)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Picker("页面", selection: $model.page) {
                        ForEach(MainPage.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .help("活动：你做了什么。记忆：Amai 了解到了什么。屏幕记录：Amai 实际看到了什么。")
                }
            }
            .toolbar(removing: .title)
            // 工具栏与页面用同一种底色：窗口从上到下是一整块浅灰，卡片与工具栏上的控件都浮在它上面。
            .containerBackground(Surface.canvas, for: .window)
            .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
            .searchable(text: $model.searchText, placement: .toolbar, prompt: Text(model.searchPrompt))
            .onSubmit(of: .search) { Task { await model.submitSearch() } }
            .background { shortcuts }
            .sheet(isPresented: Binding(get: { model.screen.erase != nil }, set: { if !$0 { model.screen.endErase() } })) {
                ObservationEraseSheet(model: model.screen)
            }
            .onChange(of: model.screen.erase == nil) { _, finished in
                if finished { Task { await model.reloadAfterErase() } }
            }
    }

    @ViewBuilder
    private var page: some View {
        switch model.page {
        case .activity:
            ActivityDayView(
                model: model.activity,
                eraseRange: { from, to in Task { await model.beginErase(from: from, to: to) } },
                openScreenHistory: { from, to in Task { await model.showScreenHistory(from: from, to: to) } }
            )
        case .memory:
            MemoryPageView(model: model.memory)
        case .screen:
            ScreenHistoryView(model: model.screen, presentsEraseSheet: false)
        }
    }

    /// ⌘1 / ⌘2 / ⌘3 切换页面。按钮不显示，只承载快捷键。
    private var shortcuts: some View {
        ZStack {
            ForEach(Array(MainPage.allCases.enumerated()), id: \.element) { index, page in
                Button(page.title) { model.page = page }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
            }
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }
}
