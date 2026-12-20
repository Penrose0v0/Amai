import AmaiModels
import AmaiHostReadPath
import SwiftUI

/// 检索用的向量服务（D1，可选）：OpenAI 兼容的 `/embeddings` 接口（Ollama、llama.cpp、LM Studio、OpenAI 等）。
/// 设置保存在 Hub；没有配置、服务不可用时检索只按关键词。服务不在本机时，被检索的内容与问题会发给它：
/// 保存前确认一次（按地址；换了地址要重新确认），确认之前 Hub 不调用它。设置页与首次引导共用。
struct EmbeddingSettingsSection: View {
    let model: AppModel
    /// 保存或跳过之后调用（引导用它来放行"下一步"）。
    var onDone: () -> Void = {}

    @State private var baseURL = ""
    @State private var modelName = ""
    @State private var keyInput = ""
    @State private var loaded = false
    @State private var busy = false
    @State private var message: String?
    @State private var confirmRemote = false

    private var current: HostEmbeddingSettings? { model.embeddingSettings }

    private var trimmedURL: String {
        var value = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") { value.removeLast() }
        return value
    }

    private var isRemote: Bool { !trimmedURL.isEmpty && !ConsolidationModelConfiguration.isOnDevice(trimmedURL) }

    var body: some View {
        Section {
            TextField("接口地址", text: $baseURL, prompt: Text(verbatim: "http://localhost:11434/v1"))
            TextField("模型", text: $modelName, prompt: Text(verbatim: "qwen3-embedding:0.6b"))
            SecureField("API Key（可选）", text: $keyInput, prompt: Text(model.embeddingKeyMasked.map { String(localized: "已保存 \($0)") } ?? String(localized: "本机服务通常不需要")))
            LabeledContent {
                HStack {
                    if current?.baseURL.isEmpty == false {
                        Button("不使用") { save(clear: true) }.disabled(busy)
                    }
                    Button("保存") { submit() }
                        .disabled(busy || trimmedURL.isEmpty || modelName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            } label: {
                Text(verbatim: message ?? status)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("检索用的向量服务")
        } footer: {
            Text("可选。助手与外部 Agent 检索你的记忆时，有了向量服务，问法与记录的措辞不同、或语言不同时也能找到；没有它或服务暂时不可用时只按关键词检索。支持 OpenAI 兼容的 /embeddings 接口，例如本机的 Ollama、llama.cpp、LM Studio，或 OpenAI。换了模型会自动重建索引。")
        }
        .onAppear(perform: load)
        .onChange(of: current) { if !loaded { load() } }
        .alert("把检索内容发给远程服务？", isPresented: $confirmRemote) {
            Button("取消", role: .cancel) {}
            Button("确认并保存") { save(clear: false, confirm: true) }
        } message: {
            Text("「\(URL(string: trimmedURL)?.host ?? trimmedURL)」不在这台 Mac 上。启用后，助手与外部 Agent 检索时，可以读到的记忆、活动记录与你的问题会发给这个服务计算向量。密码、密钥与标为受保护（L4）的内容不会发送。")
        }
    }

    private var status: String {
        guard let current else { return String(localized: "连不上 Amai Host。") }
        switch current.readiness {
        case .notConfigured: return String(localized: "未配置：只按关键词检索")
        case .ready: return current.remote ? String(localized: "已启用 · 远程 · \(current.model)") : String(localized: "已启用 · 本机 · \(current.model)")
        case .remoteNotConfirmed: return String(localized: "远程服务还没有确认：暂时只按关键词检索")
        case .unknown: return current.baseURL.isEmpty ? String(localized: "未配置：只按关键词检索") : current.model
        }
    }

    private func load() {
        guard let current else { return }
        baseURL = current.baseURL
        modelName = current.model
        loaded = true
    }

    private func submit() {
        // 远程服务：这个地址还没有确认过时先确认。本机服务不需要。
        if isRemote, current?.confirmedRemote != trimmedURL {
            confirmRemote = true
        } else {
            save(clear: false)
        }
    }

    private func save(clear: Bool, confirm: Bool = false) {
        busy = true
        message = String(localized: "正在保存…")
        let url = clear ? "" : trimmedURL
        let name = clear ? "" : modelName.trimmingCharacters(in: .whitespaces)
        let key = keyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            let error = await model.applyEmbedding(baseURL: url, model: name, apiKey: key.isEmpty ? nil : key, confirmRemote: confirm)
            busy = false
            message = error
            if error == nil {
                keyInput = ""
                if clear { baseURL = ""; modelName = "" }
                onDone()
            }
        }
    }
}
