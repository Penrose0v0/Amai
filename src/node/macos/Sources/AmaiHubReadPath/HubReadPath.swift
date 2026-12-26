// 不整体引入 AmaiCore：它的 `Observation` 类型会与 Observation 模块同名（与 AmaiMemoryUI 的做法相同）。
import enum AmaiCore.AccessPrincipal
import enum AmaiCore.AccessScope
import enum AmaiCore.PrivacyLevel
import struct AmaiCore.PrivacyVerdict
import AmaiHubClient
import AmaiModels
import AmaiMemoryUI
import AmaiProtocol
import Foundation
import ImageIO
import SwiftProtobuf

/// 阶段 4 的读路径（docs/host-client-architecture.md §8.3、§8.7）：界面的闭包经协议从 Go Hub 取数与写入。
///
/// 这里只把界面接口（`MemoryManagementEnvironment`、`PeopleEnvironment`、`ObservationBrowserEnvironment`、
/// `PrivacySettingsEnvironment`）的每个闭包换成对应的 RPC，界面代码与进程内的实现都不变。
/// 读取以连接的身份进行（owner 设备），请求里没有主体；写入一律由 Hub 记为用户本人。
///
/// 错误：Hub 的结论按存储层的错误类型还原（`StoreError`），界面的错误文案因此与进程内一致；传输层的失败原样抛出，
/// 界面显示为"操作没有完成（HubTransportError）"，不伪装成"数据文件无法打开"。
public struct HubReadPath: Sendable {
    public let client: HubClient

    public init(client: HubClient) { self.client = client }

    // MARK: 调用与错误

    func call<Request: SwiftProtobuf.Message, Reply: SwiftProtobuf.Message>(
        _ procedure: String, _ request: Request, as _: Reply.Type = Reply.self, timeout: TimeInterval? = nil
    ) async throws -> Reply {
        do {
            return try await client.unary("amai.v1." + procedure, request, as: Reply.self, timeout: timeout)
        } catch {
            throw Self.translate(error)
        }
    }

    /// 按标识读取：NOT_FOUND 还原为 nil（存储层对不存在的记录返回 nil）。
    func optional<Request: SwiftProtobuf.Message, Reply: SwiftProtobuf.Message>(
        _ procedure: String, _ request: Request, as _: Reply.Type = Reply.self
    ) async throws -> Reply? {
        do {
            return try await call(procedure, request, as: Reply.self)
        } catch StoreError.notFound {
            return nil
        }
    }

    /// Hub 的错误码到存储层的错误。说明里只有字段名、标识与原因类别（Hub 的约定），与存储层 `invalidWrite` 的说明同一套写法，
    /// 界面按其中的固定说法分出常见情况（`MemoryUIError.init`）。
    public static func translate(_ error: any Error) -> any Error {
        guard let call = error as? HubCallError else { return error }
        switch call.code {
        case .notFound: return StoreError.notFound(kind: "", id: "")
        case .permissionDenied: return StoreError.accessDenied(principal: "", scope: "")
        case .invalidArgument: return StoreError.invalidWrite(call.message)
        case .failedPrecondition:
            return call.message.contains("protected") ? StoreError.userProtected(id: "", reason: call.message) : StoreError.invalidWrite(call.message)
        case .unavailable: return StoreError.unusable(call.message)
        default: return call
        }
    }

    static func level(_ level: PrivacyLevel) -> Amai_V1_PrivacyLevel { Convert.level(level) }

    // MARK: 感知数据

    public func searchObservations(_ query: ObservationQuery) async throws -> [ObservationHit] {
        try await paged(limit: query.limit, offset: query.offset) { size, token in
            var request = Convert.observationQuery(query)
            request.pageSize = size
            request.pageToken = token
            let reply: Amai_V1_SearchObservationsResponse = try await call("ObservationService/SearchObservations", request)
            return (reply.hits.map(Convert.hit), reply.nextPageToken)
        }
    }

    public func observation(id: String) async throws -> ObservationDetail? {
        var request = Amai_V1_GetObservationRequest()
        request.id = id
        let reply: Amai_V1_GetObservationResponse? = try await optional("ObservationService/GetObservation", request)
        return reply.map { Convert.detail($0.observation) }
    }

    /// `activity` 是活动的标识：只列它的证据所在的那台设备上的那些窗口。
    public func frames(activity: String, from: Date, to: Date, limit: Int) async throws -> [ObservationFrame] {
        var request = Amai_V1_ListFramesRequest()
        request.activityID = activity
        request.fromTime = Convert.timestamp(from)
        request.toTime = Convert.timestamp(to)
        request.limit = Int32(clamping: limit)
        let reply: Amai_V1_ListFramesResponse = try await call("ObservationService/ListFrames", request)
        return reply.frames.map(Convert.frame)
    }

    public func latestObservation(from: Date, to: Date) async throws -> Date? {
        var request = Amai_V1_GetLatestObservationTimeRequest()
        request.fromTime = Convert.timestamp(from)
        request.toTime = Convert.timestamp(to)
        let reply: Amai_V1_GetLatestObservationTimeResponse = try await call("ObservationService/GetLatestObservationTime", request)
        return reply.hasLatestTime ? reply.latestTime.date : nil
    }

    public func setBlockPrivacy(ids: [Int64], level: PrivacyLevel) async throws {
        var request = Amai_V1_SetBlockPrivacyRequest()
        request.blockIds = ids
        request.level = Self.level(level)
        let _: Amai_V1_SetBlockPrivacyResponse = try await call("ObservationService/SetBlockPrivacy", request)
    }

    public func setContextPrivacy(observationId: String, field: ContextField, level: PrivacyLevel) async throws {
        var request = Amai_V1_SetContextPrivacyRequest()
        request.observationID = observationId
        request.field = field == .app ? .app : .title
        request.level = Self.level(level)
        let _: Amai_V1_SetContextPrivacyResponse = try await call("ObservationService/SetContextPrivacy", request)
    }

    public func setObservationPrivacy(id: String, level: PrivacyLevel) async throws {
        var request = Amai_V1_SetObservationPrivacyRequest()
        request.observationID = id
        request.level = Self.level(level)
        let _: Amai_V1_SetObservationPrivacyResponse = try await call("ObservationService/SetObservationPrivacy", request)
    }

    public func previewErase(from: Date, to: Date) async throws -> ObservationEraseImpact {
        var request = Amai_V1_PreviewEraseRequest()
        request.fromTime = Convert.timestamp(from)
        request.toTime = Convert.timestamp(to)
        let reply: Amai_V1_PreviewEraseResponse = try await call("ObservationService/PreviewErase", request)
        return ObservationEraseImpact(
            removed: (reply.deletedActivities + reply.deletedMemories).map(\.text),
            retained: (reply.retainedActivities + reply.retainedMemories).map(\.text),
            removedPeople: reply.deletedPeople.map(\.text)
        )
    }

    /// Hub 一侧的时间段删除（写墓碑、联动删除派生内容）。设备上的原始缓冲与本机数据库由调用方另外删除。
    /// 删除可能要清理较多的数据：时限放宽到 10 分钟。
    public func eraseRange(from: Date, to: Date) async throws -> EraseReport {
        var request = Amai_V1_EraseRangeRequest()
        request.fromTime = Convert.timestamp(from)
        request.toTime = Convert.timestamp(to)
        let reply: Amai_V1_EraseRangeResponse = try await call("ObservationService/EraseRange", request, timeout: 600)
        return Convert.counts(reply.counts)
    }

    /// 图像：`GET /v1/observations/{id}/image`。Hub 对没有图像、无权读取、过期一律回 404；对用户本人另外以
    /// `X-Amai-Image-Unavailable` 说明原因（与进程内的 `ObservationImage.unavailable` 同一组取值）。
    /// 契约不返回图像的隐私概况：还原为 `Disclosure.nothing`（界面不使用它）。
    public func image(observationId: String, maxHeight: Int) async throws -> ObservationImage? {
        let escaped = observationId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? observationId
        let response: HubClient.HTTPResponse
        do {
            response = try await client.http(method: "GET", path: "/v1/observations/\(escaped)/image?max_height=\(max(1, maxHeight))")
        } catch {
            throw Self.translate(error)
        }
        switch response.status {
        case 200:
            guard let source = CGImageSourceCreateWithData(response.body as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
            else { return .unavailable(.unreadable) }
            let masked = response.headers["x-amai-masked-regions"].flatMap(Int.init) ?? 0
            return .image(image, masked: masked, disclosure: .nothing)
        case 404:
            if let reason = response.headers["x-amai-image-unavailable"].flatMap(ImageUnavailable.init(rawValue:)) {
                return .unavailable(reason)
            }
            if let denial = response.headers["x-amai-image-denied"].flatMap(ImageDenial.init(rawValue:)) {
                return .denied(denial)
            }
            return .unavailable(.none)
        default:
            throw Self.translate(HubCallError.decode(procedure: "GET image", status: response.status, body: response.body))
        }
    }

    // MARK: 活动

    public func activities(day: String) async throws -> [ActivityRecord] {
        var request = Amai_V1_ListDayActivitiesRequest()
        request.day = day
        let reply: Amai_V1_ListDayActivitiesResponse = try await call("ActivityService/ListDayActivities", request)
        return reply.activities.map(Convert.activity)
    }

    public func activity(id: String) async throws -> ActivityRecord? {
        var request = Amai_V1_GetActivityRequest()
        request.id = id
        let reply: Amai_V1_GetActivityResponse? = try await optional("ActivityService/GetActivity", request)
        return reply.map { Convert.activity($0.activity) }
    }

    public func searchActivities(_ query: ActivityQuery) async throws -> [ActivityRecord] {
        try await paged(limit: query.limit, offset: query.offset) { size, token in
            var request = Amai_V1_SearchActivitiesRequest()
            request.keywords = query.keywords ?? ""
            request.match = Convert.match(query.match)
            if let from = query.from { request.fromTime = Convert.timestamp(from) }
            if let to = query.to { request.toTime = Convert.timestamp(to) }
            request.categories = query.categories
            request.pageSize = size
            request.pageToken = token
            let reply: Amai_V1_SearchActivitiesResponse = try await call("ActivityService/SearchActivities", request)
            return (reply.activities.map(Convert.activity), reply.nextPageToken)
        }
    }

    /// 用户本人的写入。新建时等级必须明确给出（界面总是给出用户选的等级）；更新已有记录时 Hub 不改变它的等级。
    public func saveActivity(_ write: ActivityWrite) async throws -> ActivityWriteOutcome {
        var input = Amai_V1_ActivityInput()
        input.id = write.id ?? ""
        input.day = write.day
        input.startTime = Convert.timestamp(write.start)
        input.endTime = Convert.timestamp(write.end)
        input.title = write.title
        input.summary = write.summary
        input.category = write.category
        input.apps = write.apps
        if let confidence = write.confidence { input.confidence = confidence }
        input.status = write.status.rawValue
        if case .fixed(let verdict) = write.privacy, let level = verdict.level { input.privacyLevel = Self.level(level) }
        var request = Amai_V1_SaveActivityRequest()
        request.activity = input
        let reply: Amai_V1_SaveActivityResponse = try await call("ActivityService/SaveActivity", request)
        switch reply.result {
        case .created: return .created(id: reply.id)
        case .updated: return .updated(id: reply.id)
        case .unchanged: return .unchanged(id: reply.id)
        case .userEditKept: return .userEditKept(id: reply.id, reason: reply.reason)
        case .tombstoned: return .tombstoned
        default: throw HubTransportError.malformedResponse("SaveActivity result \(reply.result.rawValue)")
        }
    }

    public func deleteActivity(id: String) async throws -> Bool {
        var request = Amai_V1_DeleteActivityRequest()
        request.id = id
        let reply: Amai_V1_DeleteActivityResponse = try await call("ActivityService/DeleteActivity", request)
        return reply.deleted
    }

    public func setActivityPrivacy(id: String, level: PrivacyLevel) async throws {
        var request = Amai_V1_SetActivityPrivacyRequest()
        request.id = id
        request.level = Self.level(level)
        let _: Amai_V1_SetActivityPrivacyResponse = try await call("ActivityService/SetActivityPrivacy", request)
    }

    /// `categories` 为 nil 时撤掉用户的设定，回到自动判断。
    public func setActivityTopics(id: String, categories: [String]?) async throws {
        var request = Amai_V1_SetActivityTopicsRequest()
        request.id = id
        request.categories = categories ?? []
        request.automatic = categories == nil
        let _: Amai_V1_SetActivityTopicsResponse = try await call("ActivityService/SetActivityTopics", request)
    }

    // MARK: 记忆

    public func searchMemories(_ query: MemoryQuery) async throws -> [MemoryRecord] {
        try await paged(limit: query.limit, offset: query.offset) { size, token in
            var request = Amai_V1_SearchMemoriesRequest()
            request.categories = query.categories
            if let section = query.section { request.section = section }
            request.statuses = query.statuses.sorted { $0.rawValue < $1.rawValue }.map(Convert.memoryStatus)
            request.keywords = query.keywords ?? ""
            request.match = Convert.match(query.match)
            request.order = query.order == .recentlyUpdated ? .recentlyUpdated : .structure
            request.pageSize = size
            request.pageToken = token
            let reply: Amai_V1_SearchMemoriesResponse = try await call("MemoryService/SearchMemories", request)
            return (reply.memories.map(Convert.memory), reply.nextPageToken)
        }
    }

    public func memory(id: String) async throws -> MemoryRecord? {
        var request = Amai_V1_GetMemoryRequest()
        request.id = id
        let reply: Amai_V1_GetMemoryResponse? = try await optional("MemoryService/GetMemory", request)
        return reply.map { Convert.memory($0.memory) }
    }

    public func createMemory(_ write: MemoryWrite) async throws -> MemoryCreation {
        var request = Amai_V1_CreateMemoryRequest()
        request.category = write.category
        if let section = write.section { request.section = section }
        request.text = write.text
        request.attributes = write.attributes
        request.sourceDays = write.sourceDays
        if case .fixed(let verdict) = write.privacy, let level = verdict.level { request.privacyLevel = Self.level(level) }
        let reply: Amai_V1_CreateMemoryResponse = try await call("MemoryService/CreateMemory", request)
        return .restored(id: reply.id, alreadyExisted: reply.alreadyExisted)
    }

    /// `MemoryChange.floor` 是记忆生成写入时的等级下限，用户的修改不带它；契约没有这一项。
    public func updateMemory(id: String, _ change: MemoryChange) async throws -> Bool {
        var request = Amai_V1_UpdateMemoryRequest()
        request.id = id
        if let text = change.text { request.text = text }
        if case .moved(let section) = change.section {
            request.moveSection = true
            if let section { request.section = section }
        }
        if let attributes = change.attributes {
            var map = Amai_V1_AttributeMap()
            map.values = attributes
            request.attributes = map
        }
        let reply: Amai_V1_UpdateMemoryResponse = try await call("MemoryService/UpdateMemory", request)
        return reply.changed
    }

    public func confirmMemory(id: String) async throws {
        var request = Amai_V1_ConfirmMemoryRequest()
        request.id = id
        let _: Amai_V1_ConfirmMemoryResponse = try await call("MemoryService/ConfirmMemory", request)
    }

    public func retireMemory(id: String) async throws -> Bool {
        var request = Amai_V1_RetireMemoryRequest()
        request.id = id
        let reply: Amai_V1_RetireMemoryResponse = try await call("MemoryService/RetireMemory", request)
        return reply.retired
    }

    public func deleteMemory(id: String) async throws -> Bool {
        var request = Amai_V1_DeleteMemoryRequest()
        request.id = id
        let reply: Amai_V1_DeleteMemoryResponse = try await call("MemoryService/DeleteMemory", request)
        return reply.deleted
    }

    public func setMemoryPrivacy(id: String, level: PrivacyLevel) async throws {
        var request = Amai_V1_SetMemoryPrivacyRequest()
        request.id = id
        request.level = Self.level(level)
        let _: Amai_V1_SetMemoryPrivacyResponse = try await call("MemoryService/SetMemoryPrivacy", request)
    }

    public func memoryRevisions(id: String) async throws -> [MemoryRevision] {
        var request = Amai_V1_ListMemoryRevisionsRequest()
        request.id = id
        let reply: Amai_V1_ListMemoryRevisionsResponse = try await call("MemoryService/ListMemoryRevisions", request)
        return reply.revisions.map(Convert.revision)
    }

    public func mergedMemories(into id: String) async throws -> [MemoryRecord] {
        var request = Amai_V1_ListMergedMemoriesRequest()
        request.id = id
        let reply: Amai_V1_ListMergedMemoriesResponse = try await call("MemoryService/ListMergedMemories", request)
        return reply.memories.map(Convert.memory)
    }

    // MARK: 笔记

    public func notes(scope: NoteScope) async throws -> [NoteRecord] {
        var request = Amai_V1_ListNotesRequest()
        request.scope = Convert.noteScope(scope)
        let reply: Amai_V1_ListNotesResponse = try await call("NoteService/ListNotes", request)
        return reply.notes.map { Convert.note($0, fallbackScope: scope) }
    }

    public func createNote(scope: NoteScope, body: String, level: PrivacyLevel) async throws -> String {
        var request = Amai_V1_CreateNoteRequest()
        request.scope = Convert.noteScope(scope)
        request.body = body
        request.privacyLevel = Self.level(level)
        let reply: Amai_V1_CreateNoteResponse = try await call("NoteService/CreateNote", request)
        return reply.id
    }

    public func updateNote(id: String, body: String) async throws {
        var request = Amai_V1_UpdateNoteRequest()
        request.id = id
        request.body = body
        let _: Amai_V1_UpdateNoteResponse = try await call("NoteService/UpdateNote", request)
    }

    public func deleteNote(id: String) async throws -> Bool {
        var request = Amai_V1_DeleteNoteRequest()
        request.id = id
        let reply: Amai_V1_DeleteNoteResponse = try await call("NoteService/DeleteNote", request)
        return reply.deleted
    }

    public func setNotePrivacy(id: String, level: PrivacyLevel) async throws {
        var request = Amai_V1_SetNotePrivacyRequest()
        request.id = id
        request.level = Self.level(level)
        let _: Amai_V1_SetNotePrivacyResponse = try await call("NoteService/SetNotePrivacy", request)
    }

    // MARK: 证据

    public func evidence(of source: DerivedRef) async throws -> EvidenceList? {
        var request = Amai_V1_ListEvidenceRequest()
        request.source = Convert.derived(source)
        guard let reply: Amai_V1_ListEvidenceResponse = try await optional("EvidenceService/ListEvidence", request) else { return nil }
        return .restored(links: reply.links.compactMap(Convert.link), hiddenCount: reply.hasHiddenCount ? Int(reply.hiddenCount) : nil)
    }

    /// 界面逐条描述证据的终点；契约是批量的，这里一次只问一条（与界面的调用方式一致，不改界面）。
    public func describeEvidence(_ target: EvidenceTarget) async throws -> EvidenceDescription? {
        var request = Amai_V1_DescribeEvidenceRequest()
        request.targets = [Convert.target(target)]
        let reply: Amai_V1_DescribeEvidenceResponse = try await call("EvidenceService/DescribeEvidence", request)
        guard let item = reply.items.first, item.hasDescription_p else { return nil }
        switch item.description_p.description_p {
        case .activity(let record)?:
            return .activity(Convert.activity(record))
        case .observation(let o)?:
            return .observation(ObservationEvidence(
                id: o.id, wallTime: o.wallTime.date, appName: o.hasAppName ? o.appName : nil,
                windowTitle: o.hasWindowTitle ? o.windowTitle : nil, excerpt: o.excerpt
            ))
        case .block(let b)?:
            return .block(.restored(
                blockId: b.blockID, text: b.text, privacyLevel: Convert.level(b.privacyLevel),
                observationId: b.hasObservationID ? b.observationID : nil, wallTime: b.hasWallTime ? b.wallTime.date : nil,
                appName: b.hasAppName ? b.appName : nil, windowTitle: b.hasWindowTitle ? b.windowTitle : nil
            ))
        case nil:
            return nil
        }
    }

    // MARK: 人物

    public func peopleOverview() async throws -> [PersonOverview] {
        let reply: Amai_V1_ListPeopleOverviewResponse = try await call("PeopleService/ListPeopleOverview", Amai_V1_ListPeopleOverviewRequest())
        return reply.people.map {
            PersonOverview(
                person: Convert.person($0.person), memoryCount: Int($0.memoryCount),
                lastMemoryAt: $0.hasLastMemoryTime ? $0.lastMemoryTime.date : nil
            )
        }
    }

    public func person(id: String) async throws -> PersonRecord? {
        var request = Amai_V1_GetPersonRequest()
        request.id = id
        let reply: Amai_V1_GetPersonResponse? = try await optional("PeopleService/GetPerson", request)
        return reply.map { Convert.person($0.person) }
    }

    public func memories(ofPerson id: String) async throws -> [MemoryRecord]? {
        var request = Amai_V1_ListPersonMemoriesRequest()
        request.personID = id
        let reply: Amai_V1_ListPersonMemoriesResponse? = try await optional("PeopleService/ListPersonMemories", request)
        return reply.map { $0.memories.map(Convert.memory) }
    }

    public func people(linkedTo memoryIds: [String]) async throws -> [String: [PersonRecord]] {
        var request = Amai_V1_ListLinkedPeopleRequest()
        request.memoryIds = memoryIds
        let reply: Amai_V1_ListLinkedPeopleResponse = try await call("PeopleService/ListLinkedPeople", request)
        return reply.people.mapValues { $0.people.map(Convert.person) }
    }

    public func personLinks() async throws -> [String: [String]] {
        let reply: Amai_V1_ListPersonLinksResponse = try await call("PeopleService/ListPersonLinks", Amai_V1_ListPersonLinksRequest())
        return reply.links.mapValues(\.personIds)
    }

    public func personSources(id: String) async throws -> [EvidenceLink] {
        var request = Amai_V1_ListPersonSourcesRequest()
        request.personID = id
        let reply: Amai_V1_ListPersonSourcesResponse = try await call("PeopleService/ListPersonSources", request)
        return reply.sources.compactMap(Convert.link)
    }

    public func personRevisions(id: String) async throws -> [PersonRevision] {
        var request = Amai_V1_ListPersonRevisionsRequest()
        request.personID = id
        let reply: Amai_V1_ListPersonRevisionsResponse = try await call("PeopleService/ListPersonRevisions", request)
        return reply.revisions.map(Convert.personRevision)
    }

    public func searchPeople(_ query: PersonQuery) async throws -> [PersonRecord] {
        try await paged(limit: query.limit, offset: query.offset) { size, token in
            var request = Amai_V1_SearchPeopleRequest()
            request.keywords = query.keywords ?? ""
            request.match = Convert.match(query.match)
            request.pageSize = size
            request.pageToken = token
            let reply: Amai_V1_SearchPeopleResponse = try await call("PeopleService/SearchPeople", request)
            return (reply.people.map(Convert.person), reply.nextPageToken)
        }
    }

    /// 存储层对空的状态集合返回空（`personMerges` 的 `guard !statuses.isEmpty`），契约里空的集合表示"全部状态"：
    /// 这里保持存储层的语义，空集合不发请求。
    public func personMerges(statuses: Set<PersonMergeStatus>, involving person: String?) async throws -> [PersonMergeRecord] {
        guard !statuses.isEmpty else { return [] }
        var request = Amai_V1_ListPersonMergesRequest()
        request.statuses = statuses.sorted { $0.rawValue < $1.rawValue }.map(Convert.mergeStatus)
        if let person { request.involving = person }
        let reply: Amai_V1_ListPersonMergesResponse = try await call("PeopleService/ListPersonMerges", request)
        return reply.merges.map(Convert.merge)
    }

    public func profilesMerged(into id: String) async throws -> [PersonRecord] {
        var request = Amai_V1_ListMergedProfilesRequest()
        request.personID = id
        let reply: Amai_V1_ListMergedProfilesResponse = try await call("PeopleService/ListMergedProfiles", request)
        return reply.people.map(Convert.person)
    }

    public func createPerson(_ write: PersonWrite, memories: [String]) async throws -> PersonRecord {
        var request = Amai_V1_CreatePersonRequest()
        request.displayName = write.displayName
        request.aliases = write.aliases
        request.attributes = write.attributes
        if case .fixed(let verdict) = write.privacy, let level = verdict.level { request.privacyLevel = Self.level(level) }
        request.memoryIds = memories
        let reply: Amai_V1_CreatePersonResponse = try await call("PeopleService/CreatePerson", request)
        return Convert.person(reply.person)
    }

    /// `addAliases`、`mergeAttributes` 与 `floor` 是记忆生成的增量写法，用户界面不用；契约没有它们，给出时拒绝而不是悄悄丢掉。
    public func updatePerson(id: String, _ change: PersonChange) async throws -> Bool {
        guard change.addAliases.isEmpty, change.mergeAttributes.isEmpty else {
            throw StoreError.invalidWrite("incremental person changes are not part of the protocol")
        }
        var request = Amai_V1_UpdatePersonRequest()
        request.id = id
        if let name = change.displayName { request.displayName = name }
        if let aliases = change.aliases {
            var list = Amai_V1_StringList()
            list.values = aliases
            request.aliases = list
        }
        if let attributes = change.attributes {
            var map = Amai_V1_AttributeMap()
            map.values = attributes
            request.attributes = map
        }
        let reply: Amai_V1_UpdatePersonResponse = try await call("PeopleService/UpdatePerson", request)
        return reply.changed
    }

    public func deletePerson(id: String) async throws -> Bool {
        var request = Amai_V1_DeletePersonRequest()
        request.id = id
        let reply: Amai_V1_DeletePersonResponse = try await call("PeopleService/DeletePerson", request)
        return reply.deleted
    }

    public func setPersonPrivacy(id: String, level: PrivacyLevel) async throws {
        var request = Amai_V1_SetPersonPrivacyRequest()
        request.id = id
        request.level = Self.level(level)
        let _: Amai_V1_SetPersonPrivacyResponse = try await call("PeopleService/SetPersonPrivacy", request)
    }

    public func linkPersonMemory(personId: String, memoryId: String) async throws -> PersonLinkOutcome {
        var request = Amai_V1_LinkPersonMemoryRequest()
        request.personID = personId
        request.memoryID = memoryId
        let reply: Amai_V1_LinkPersonMemoryResponse = try await call("PeopleService/LinkPersonMemory", request)
        return reply.alreadyLinked ? .alreadyLinked : .linked
    }

    public func unlinkPersonMemory(personId: String, memoryId: String) async throws -> Bool {
        var request = Amai_V1_UnlinkPersonMemoryRequest()
        request.personID = personId
        request.memoryID = memoryId
        let reply: Amai_V1_UnlinkPersonMemoryResponse = try await call("PeopleService/UnlinkPersonMemory", request)
        return reply.unlinked
    }

    public func mergePeople(keeping: String, merging: String, proposal: Int64?) async throws -> PersonMergeRecord {
        var request = Amai_V1_MergePeopleRequest()
        request.keepingID = keeping
        request.mergingID = merging
        request.proposalID = proposal ?? 0
        let reply: Amai_V1_MergePeopleResponse = try await call("PeopleService/MergePeople", request)
        return Convert.merge(reply.merge)
    }

    public func undoPersonMerge(id: Int64) async throws {
        var request = Amai_V1_UndoPersonMergeRequest()
        request.mergeID = id
        let _: Amai_V1_UndoPersonMergeResponse = try await call("PeopleService/UndoPersonMerge", request)
    }

    public func rejectPersonMerge(id: Int64) async throws {
        var request = Amai_V1_RejectPersonMergeRequest()
        request.mergeID = id
        let _: Amai_V1_RejectPersonMergeResponse = try await call("PeopleService/RejectPersonMerge", request)
    }

    /// "识别人物"的结论。界面文字由 App 本地化（与进程内的 `identifyPeople` 用同一组说法）。可能运行数分钟。
    public enum IdentifyOutcome: Sendable, Equatable {
        case completed, incomplete, busy, modelUnavailable, generationDisabled, failed
    }

    public func identifyPeople() async throws -> IdentifyOutcome {
        let reply: Amai_V1_IdentifyPeopleResponse = try await call(
            "PeopleService/IdentifyPeople", Amai_V1_IdentifyPeopleRequest(), timeout: 3600
        )
        switch reply.result {
        case .completed: return .completed
        case .incomplete: return .incomplete
        case .busy: return .busy
        case .modelUnavailable: return .modelUnavailable
        case .generationDisabled: return .generationDisabled
        default: return .failed
        }
    }

    // MARK: 隐私与授权、统计、设置、状态

    public func grants() async throws -> [AccessGrant] {
        let reply: Amai_V1_ListGrantsResponse = try await call("PrivacyService/ListGrants", Amai_V1_ListGrantsRequest())
        return reply.grants.compactMap(Convert.grant)
    }

    public func setGrant(principal: AccessPrincipal, scope: AccessScope, level: PrivacyLevel, sensitiveConfirmed: Bool, allowsImages: Bool) async throws {
        var request = Amai_V1_SetGrantRequest()
        request.principal = principal.identifier
        request.scope = scope.storageValue
        request.maxLevel = Self.level(level)
        request.sensitiveConfirmed = sensitiveConfirmed
        request.allowsImages = allowsImages
        let _: Amai_V1_SetGrantResponse = try await call("PrivacyService/SetGrant", request)
    }

    public func removeGrant(principal: AccessPrincipal, scope: AccessScope) async throws {
        var request = Amai_V1_RemoveGrantRequest()
        request.principal = principal.identifier
        request.scope = scope.storageValue
        let _: Amai_V1_RemoveGrantResponse = try await call("PrivacyService/RemoveGrant", request)
    }

    public func statistics() async throws -> StoreStatistics {
        let reply: Amai_V1_GetStatisticsResponse = try await call("PrivacyService/GetStatistics", Amai_V1_GetStatisticsRequest())
        return Convert.statistics(reply)
    }

    /// 保留期限与设置的版本号。
    public func retention() async throws -> Amai_V1_GetRetentionResponse {
        try await call("PrivacyService/GetRetention", Amai_V1_GetRetentionRequest())
    }

    /// 改感知文字的保留期限。界面没有"读到的版本"这个概念：先读当前版本再写（同一个用户在两处同时改时，后写的生效）。
    public func setTextRetention(days: Int?) async throws {
        let current = try await retention()
        var request = Amai_V1_SetRetentionRequest()
        if let days { request.textRetentionDays = Int32(clamping: days) }
        request.settingsVersion = current.settingsVersion
        let _: Amai_V1_SetRetentionResponse = try await call("PrivacyService/SetRetention", request)
    }

    public func settings() async throws -> Amai_V1_GetSettingsResponse {
        try await call("SettingsService/GetSettings", Amai_V1_GetSettingsRequest())
    }

    /// 改"是否允许把图像发给云端引擎"。同样先读版本再写。
    public func setCloudEngineImages(_ allowed: Bool) async throws {
        let current = try await settings()
        var request = Amai_V1_UpdateSettingsRequest()
        request.settings.cloudEngineImages = allowed
        request.updateMask = Google_Protobuf_FieldMask(protoPaths: ["cloud_engine_images"])
        request.expectedVersion = current.version
        let _: Amai_V1_UpdateSettingsResponse = try await call("SettingsService/UpdateSettings", request)
    }

    public func status() async throws -> Amai_V1_GetStatusResponse {
        try await call("StatusService/GetStatus", Amai_V1_GetStatusRequest())
    }

    // MARK: 分页

    /// 契约用不透明游标分页，存储层的查询用偏移：从头翻到偏移处，再取够 `limit` 条。
    func paged<Item>(
        limit: Int, offset: Int, page: (_ size: Int32, _ token: String) async throws -> (items: [Item], next: String)
    ) async throws -> [Item] {
        let wanted = offset + max(0, limit)
        var all: [Item] = []
        var token = ""
        while all.count < wanted {
            let (items, next) = try await page(Int32(min(500, max(1, wanted - all.count))), token)
            all += items
            if next.isEmpty || items.isEmpty { break }
            token = next
        }
        return Array(all.dropFirst(offset).prefix(limit))
    }
}
