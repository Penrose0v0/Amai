import AmaiCore
@testable import AmaiModels
import Foundation
import Testing
@testable import AmaiMemoryUI

private typealias Scene = MemoryUIScene

@Suite("Activity page")
@MainActor
struct ActivityPageModelTests {
    @Test("a day lists its activities oldest first, with the day digest kept apart from the user's notes")
    func load() async throws {
        let scene = try await Scene.make()
        let model = scene.activityModel()
        #expect(model.dayKey == Scene.today)
        #expect(model.isToday)
        await model.refreshIfNeeded()
        #expect(model.phase == .loaded)
        #expect(model.activities.map(\.id) == [scene.a2, scene.a1])
        #expect(model.digests.map(\.id) == [scene.digest])
        #expect(model.userNotes.map(\.id) == [scene.note])
        #expect(model.userNotes.first?.body == "今天和小林约了周五吃饭\n")

        // 不翻到今天之后；前一天没有数据。
        await model.shiftDay(by: 1)
        #expect(model.dayKey == Scene.today)
        await model.shiftDay(by: -1)
        #expect(model.dayKey != Scene.today)
        #expect(model.activities.isEmpty && model.userNotes.isEmpty && model.digests.isEmpty)
        #expect(model.phase == .loaded)

        // App 的证据跳转：回到某天的某条活动。
        await model.show(activityId: scene.a1, day: Scene.today)
        #expect(model.dayKey == Scene.today)
        #expect(model.selectedActivity?.title == "实现截图采集")
    }

    private static func record(_ id: String, _ from: Double, _ to: Double, category: String = "work", origin: String = "agent:run") -> ActivityRecord {
        ActivityRecord(
            id: id, day: Scene.today, start: Scene.time(from * 60), end: Scene.time(to * 60), title: id, summary: "", category: category,
            apps: [], confidence: nil, origin: origin, status: .closed, userEditedAt: nil, privacyLevel: .personal, privacyBasis: nil,
            createdAt: Scene.now, updatedAt: Scene.now, topics: nil
        )
    }

    @Test("overlapping activities count once in the day's total; idle and skipped spans are not activity")
    func dayStatistics() {
        let statistics = DayActivityStatistics([
            Self.record("late", 50, 60, origin: "user"), Self.record("code", 0, 40), Self.record("video", 10, 30), Self.record("remote", 20, 50),
            Self.record("next", 58, 100), Self.record("away", 0, 200, category: "idle"), Self.record("skipped", 100, 130, origin: "rule:privacy"),
            Self.record("instant", 5, 5),
        ])
        #expect(statistics.total == 100 * 60)
        // 10–40 与 58–60。
        #expect(statistics.parallel == 32 * 60)
        #expect(statistics.concurrent["code"] == ["video", "remote"])
        #expect(statistics.concurrent["video"] == ["code", "remote"])
        #expect(statistics.concurrent["remote"] == ["code", "video"])
        // 首尾相接、或只在交界处重叠两分钟：不说"同时进行"。
        #expect(statistics.concurrent["late"] == nil && statistics.concurrent["next"] == nil)
        #expect(statistics.concurrent["away"] == nil)
        #expect(DayActivityStatistics([]) == DayActivityStatistics())
        // 有别的事时，短的一件整段都在里面也算。
        #expect(DayActivityStatistics([Self.record("long", 0, 60), Self.record("call", 20, 24)]).concurrent == ["long": ["call"], "call": ["long"]])
    }

    @Test("an activity's evidence is its observations, and opening one goes through the app's closure")
    func evidence() async throws {
        let scene = try await Scene.make()
        let probe = EvidenceProbe()
        let model = scene.activityModel(opened: probe)
        await model.load()
        await model.select(.activity(scene.a1))
        guard case .loaded(let items, _) = model.evidence else { throw ObservationUITestFailure() }
        let item = try #require(items.first)
        guard case .observation(let observation)? = item.description else { throw ObservationUITestFailure() }
        #expect(observation.id == "xcode-1")
        #expect(observation.appName == "Xcode")
        #expect(observation.excerpt.contains("func captureFrame()"))
        model.open(item)
        #expect(probe.destinations == [.observation(id: "xcode-1", wallTime: Scene.time(-3600))])
    }

    @Test("editing title, summary and time is a user edit that later automatic writes cannot undo")
    func editActivity() async throws {
        let scene = try await Scene.make()
        let model = scene.activityModel()
        await model.load()
        await model.select(.activity(scene.a1))
        // 等级继承自关键证据 xcode-1（其中有 L2 的内容块）。
        let levelBefore = try #require(model.selectedActivity?.privacyLevel)
        #expect(levelBefore == .sensitive)
        model.beginEditActivity()
        #expect(model.activityEditor?.title == "实现截图采集")
        model.activityEditor?.title = "  实现窗口截图采集 "
        model.activityEditor?.summary = "改成逐窗口截图"
        model.activityEditor?.start = Scene.time(-3900)
        await model.saveActivityEditor()
        #expect(model.activityEditor == nil)
        let edited = try #require(model.selectedActivity)
        #expect(edited.title == "实现窗口截图采集")
        #expect(edited.summary == "改成逐窗口截图")
        #expect(edited.start == Scene.time(-3900))
        #expect(edited.userEditedAt != nil)
        // 用户自己的修改不改变等级。
        #expect(edited.privacyLevel == levelBefore && edited.privacyBasis == .inherited)

        // 之后的自动整理只能延长时间、补充来源，标题保持用户的版本，也不能删除它。
        let a1 = scene.a1
        let outcome = try await scene.store.write { data in
            try data.upsertActivity(
                ActivityWrite(id: a1, day: Scene.today, start: Scene.time(-3600), end: Scene.time(-1700), title: "Agent 的标题",
                              summary: "", category: "coding", privacy: .inherited(floor: .none)),
                by: Scene.run
            )
        }
        guard case .userEditKept = outcome else { throw ObservationUITestFailure() }
        #expect(await scene.activity(scene.a1)?.title == "实现窗口截图采集")
        await #expect(throws: StoreError.self) { try await scene.store.write { try $0.deleteActivity(id: a1, by: Scene.run) } }
    }

    @Test("activity editor validation: empty title, end before start; moving to another day is reported")
    func editValidation() async throws {
        let scene = try await Scene.make()
        let model = scene.activityModel()
        await model.load()
        await model.select(.activity(scene.a2))
        model.beginEditActivity()
        model.activityEditor?.title = " "
        await model.saveActivityEditor()
        #expect(model.activityEditor?.error == .emptyText)
        model.activityEditor?.title = "阅读天气"
        model.activityEditor?.end = Scene.time(-8000)
        await model.saveActivityEditor()
        #expect(model.activityEditor?.error == .invalidRange)

        model.activityEditor?.start = Scene.time(-86_400 - 7200)
        model.activityEditor?.end = Scene.time(-86_400 - 6600)
        await model.saveActivityEditor()
        #expect(model.activityEditor == nil)
        #expect(model.notice?.contains("已移到那一天") == true)
        #expect(model.activities.map(\.id) == [scene.a1])
        #expect(model.selection == nil)
    }

    @Test("deleting an activity asks first; memories that cite it keep a link marked as deleted")
    func deleteActivity() async throws {
        let scene = try await Scene.make()
        let model = scene.activityModel()
        await model.load()
        await model.select(.activity(scene.a1))
        model.requestDeleteSelection()
        let prompt = try #require(model.pendingDeletion)
        #expect(prompt == .activity(id: scene.a1, title: "实现截图采集"))
        #expect(prompt.message.contains("来源已删除"))
        model.cancelDeletion()
        #expect(await scene.activity(scene.a1) != nil)

        model.requestDeleteSelection()
        await model.confirmDeletion()
        #expect(model.actionError == nil)
        #expect(model.activities.map(\.id) == [scene.a2])
        #expect(model.selection == nil)
        #expect(await scene.activity(scene.a1) == nil)
        let m1 = scene.m1
        let links = try #require(await scene.store.read { $0.evidence(of: .memory(m1)) }).links
        #expect(links.first { $0.target == .activity(scene.a1) }?.state == .sourceDeleted)
        #expect(try await scene.memory(scene.m1) != nil)
    }

    @Test("activity and note levels are set by the user")
    func levels() async throws {
        let scene = try await Scene.make()
        let model = scene.activityModel()
        await model.load()
        await model.select(.activity(scene.a2))
        await model.setActivityLevel(.cloudProhibited)
        #expect(model.selectedActivity?.privacyLevel == .cloudProhibited)
        #expect(model.selectedActivity?.privacyBasis == .user)

        await model.select(.note(scene.note))
        await model.setNoteLevel(.shareable)
        #expect(model.selectedNote?.privacyLevel == .shareable)

        // 日终摘要由系统生成：不在这里改等级、编辑或删除。
        await model.select(.note(scene.digest))
        await model.setNoteLevel(.restricted)
        #expect(model.selectedNote?.privacyLevel == .personal)
        model.beginEditNote()
        #expect(model.noteEditor == nil)
        model.requestDeleteSelection()
        #expect(model.pendingDeletion == nil)
    }

    @Test("the categories an activity touches can be set by the user and handed back")
    func topics() async throws {
        let scene = try await Scene.make()
        let model = scene.activityModel()
        await model.load()
        await model.select(.activity(scene.a2))
        #expect(model.canSetActivityTopics)
        #expect(model.selectedActivity?.topics == nil)
        await model.setActivityTopics(["work", "health"])
        #expect(model.selectedActivity?.topics == ActivityTopics(categories: ["work", "health"], byUser: true))
        await model.setActivityTopics(nil)
        #expect(model.selectedActivity?.topics == nil)

        #expect(ActivityTopicsRow.toggled("health", on: true, in: ["finance", "work"]) == ["work", "health", "finance"])
        #expect(ActivityTopicsRow.toggled("work", on: false, in: ["finance", "work"]) == ["finance"])
    }

    @Test("notes can be created, edited and deleted; bodies are kept byte for byte")
    func notes() async throws {
        let scene = try await Scene.make()
        let model = scene.activityModel()
        await model.load()

        model.beginNewNote()
        #expect(model.noteEditor?.level == .personal)
        model.noteEditor?.body = "   "
        await model.saveNoteEditor()
        #expect(model.noteEditor?.error == .emptyText)
        model.noteEditor?.body = "  记得给妈妈打电话\n\n"
        model.noteEditor?.level = .sensitive
        await model.saveNoteEditor()
        #expect(model.noteEditor == nil)
        let created = try #require(model.selectedNote)
        #expect(created.body == "  记得给妈妈打电话\n\n")
        #expect(created.origin == "user")
        #expect(created.privacyLevel == .sensitive && created.privacyBasis == .user)
        #expect(model.userNotes.count == 2)
        #expect(model.digests.count == 1)

        model.beginEditNote()
        model.noteEditor?.body = "记得周日给妈妈打电话"
        await model.saveNoteEditor()
        #expect(model.selectedNote?.body == "记得周日给妈妈打电话")

        model.requestDeleteSelection()
        guard case .note(let id, _)? = model.pendingDeletion else { throw ObservationUITestFailure() }
        #expect(id == created.id)
        await model.confirmDeletion()
        #expect(model.userNotes.map(\.id) == [scene.note])
        #expect(await scene.store.read { $0.notes(scope: .day(Scene.today)) }.count == 2)
    }

    @Test("before the switch the activity page is read-only")
    func readOnly() async throws {
        let scene = try await Scene.make()
        let model = scene.activityModel(isPreview: true)
        await model.load()
        #expect(model.activities.count == 2)
        await model.select(.activity(scene.a1))
        guard case .loaded = model.evidence else { throw ObservationUITestFailure() }

        model.beginEditActivity()
        #expect(model.activityEditor == nil && model.actionError == .readOnly)
        await model.setActivityLevel(.shareable)
        model.requestDeleteSelection()
        #expect(model.pendingDeletion == nil)
        model.beginNewNote()
        #expect(model.noteEditor == nil)
        await model.select(.note(scene.note))
        model.beginEditNote()
        await model.setNoteLevel(.shareable)
        #expect(model.noteEditor == nil)

        model.activityEditor = ActivityEditor(id: scene.a1, title: "预览里改的", summary: "", start: Scene.time(-3600), end: Scene.time(-1800))
        await model.saveActivityEditor()
        #expect(model.activityEditor?.error == .readOnly)
        model.noteEditor = NoteEditor(mode: .create, body: "预览里写的", level: .personal)
        await model.saveNoteEditor()
        #expect(model.noteEditor?.error == .readOnly)

        let a1 = try #require(await scene.activity(scene.a1))
        #expect(a1.title == "实现截图采集" && a1.userEditedAt == nil && a1.privacyBasis == .inherited)
        #expect(await scene.store.read { $0.notes(scope: .day(Scene.today)) }.count == 2)
    }

    @Test("store failures show an explanation instead of crashing")
    func failures() async throws {
        let failing = ActivityPageModel(env: .unavailable(.unusable, isPreview: false), calendar: Scene.calendar)
        await failing.load()
        #expect(failing.phase == .failed(.storeUnusable))

        let scene = try await Scene.make()
        var env = scene.environment()
        env.saveActivity = { _ in throw StoreError.invalidWrite("activity ends before it starts") }
        env.deleteNote = { _ in throw StoreError.unusable("disk") }
        env.createNote = { _, _, _ in throw ObservationUITestFailure() }
        env.activity = { _ in nil }
        let model = ActivityPageModel(env: env, calendar: Scene.calendar)
        await model.load()

        // 编辑时这条活动已经不在了：不把它重新建出来。
        await model.select(.activity(scene.a1))
        model.beginEditActivity()
        await model.saveActivityEditor()
        #expect(model.activityEditor?.error == .notFound)
        model.cancelActivityEditor()

        model.beginNewNote()
        model.noteEditor?.body = "笔记"
        await model.saveNoteEditor()
        #expect(model.noteEditor?.error == .failed("ObservationUITestFailure"))
        model.cancelNoteEditor()

        await model.select(.note(scene.note))
        model.requestDeleteSelection()
        await model.confirmDeletion()
        #expect(model.actionError == .storeUnusable)
        #expect(model.userNotes.map(\.id) == [scene.note])
        #expect(model.phase == .loaded)
    }
}
