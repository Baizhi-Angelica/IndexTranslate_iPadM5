//
//  ExperimentalServerView.swift
//  ITXTranslate
//
//  ⓘ →「实验功能」二级页面：
//  1. 局域网 llama.cpp HTTP 服务（Responses API / Chat Completions / 任意 4B·8B GGUF / Low Think / 最大 64K 上下文）
//  2. iPad Tandem OLED 全黑防烧屏挂机（持续平滑滚动浅白字提示双击退出，保持前台满血 Metal GPU）
//  3. 长程任务与锁屏可实现性探测（热状态 / 剩余 Jetsam 内存 / 锁屏心跳探针）
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ExperimentalServerView: View {

    @ObservedObject var model: AppModel
    @ObservedObject var server: LANServerManager
    @ObservedObject var diagnostics: LongRunDiagnostics

    @Environment(\.colorScheme) private var colorScheme
    @State private var showFileImporter: Bool = false
    @State private var copiedTag: String = ""

    private let maxOutChoices: [Int32] = [512, 1024, 2048, 4096]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                serverControlCard
                burnInGuardCard
                modelSelectionCard
                longRunProbeCard
                if !server.recentLogs.isEmpty {
                    serverLogCard
                }
            }
            .padding(20)
        }
        .navigationTitle("实验功能")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            server.availableModels = ModelStore.listServerModels()
            server.refreshLANIP()
            server.syncDefaultModelIfNeeded(availableModels: server.availableModels,
                                            currentTranslatorModel: model.currentModelName)
            diagnostics.startTelemetryTimer()
        }
        .onDisappear { diagnostics.stopTelemetryTimer() }
        .fileImporter(isPresented: $showFileImporter,
                      allowedContentTypes: [UTType.data],
                      allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first {
                    model.importModelForServer(url: url)
                }
            case .failure(let error):
                server.errorMessage = "导入模型失败：\(error.localizedDescription)"
            }
        }
    }

    // MARK: - 1. 局域网 LLM 服务

    private var serverControlCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Circle()
                    .fill(server.isRunning ? Color.green : (server.isStarting ? Color.orange : Color.secondary.opacity(0.5)))
                    .frame(width: 9, height: 9)
                Text("局域网 llama.cpp 服务")
                    .font(.system(size: 17, weight: .semibold))
                Spacer()
                if server.isRunning {
                    Text("Metal GPU · \(server.activeContextLength / 1024)K")
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.green.opacity(colorScheme == .dark ? 0.25 : 0.14)))
                        .foregroundStyle(Color.green)
                }
            }

            Text("开启后同一 Wi-Fi 下的电脑、手机或脚本可直接调用 OpenAI Responses API（/v1/responses）与 Chat Completions（/v1/chat/completions），全程走 M5 Metal GPU。")
                .font(.system(size: 13))
                .foregroundStyle(Color.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if !server.errorMessage.isEmpty {
                Text(server.errorMessage)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                if server.isRunning {
                    server.stopServer()
                } else {
                    Task { @MainActor in
                        await server.startServer()
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    if server.isStarting {
                        ProgressView()
                            .controlSize(.small)
                            .tint(Color.white)
                    } else {
                        Image(systemName: server.isRunning ? "stop.fill" : "play.fill")
                    }
                    Text(server.isStopping ? "释放模型中…" : server.isStarting ? "启动中…" : server.isRunning ? "停止局域网服务" : "启动局域网服务")
                        .font(.system(size: 15, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(server.isRunning ? Color.red : Color.accentColor))
                .foregroundStyle(Color.white)
            }
            .buttonStyle(.plain)
            .disabled(server.isStarting || server.isStopping || (!server.isRunning && (model.isListening || model.isStartingListening || model.isDownloading || model.isLoadingModel || model.isImportingServerModel)))

            if server.isRunning {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("接口地址")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Color.secondary)
                        Spacer()
                        Button {
                            copyWithFeedback(server.baseURLString, tag: "url")
                        } label: {
                            Label(copiedTag == "url" ? "已复制" : "复制地址",
                                  systemImage: copiedTag == "url" ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(Color.accentColor)
                    }

                    Text(server.baseURLString)
                        .font(.system(size: 14, weight: .medium, design: .monospaced))
                        .textSelection(.enabled)

                    Text("端点：POST /v1/responses · POST /v1/chat/completions · GET /v1/models · GET /health")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 14) {
                        Text("累计请求：\(server.totalRequests)")
                        Text("进行中：\(server.activeRequests)")
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(Color.secondary)

                    if !server.lastRequestSummary.isEmpty {
                        Text(server.lastRequestSummary)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Color.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Button {
                        copyWithFeedback(server.curlResponsesExample, tag: "curl")
                    } label: {
                        Label(copiedTag == "curl" ? "已复制 curl 测试命令" : "复制 /v1/responses 测试命令（curl）",
                              systemImage: copiedTag == "curl" ? "checkmark.circle.fill" : "terminal")
                            .font(.system(size: 13, weight: .medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color(.tertiarySystemBackground)))
                            .foregroundStyle(copiedTag == "curl" ? Color.green : Color.primary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(.systemBackground).opacity(colorScheme == .dark ? 0.45 : 0.85)))
            }
        }
        .padding(16)
        .background(cardBackground)
    }

    // MARK: - 2. 全黑防烧屏模式（替代锁屏，保持满血 Metal）

    private var burnInGuardCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("全黑防烧屏模式（替代锁屏挂机）")
                .font(.system(size: 16, weight: .semibold))

            Text("iPadOS 禁止在真正锁屏/后台提交 Metal GPU 指令。开启全黑防烧屏模式后，App 保持前台满血 Metal 加速，Tandem OLED 纯黑像素完全熄灭，画面仅显示较浅色白字「双击屏幕任意位置退出」与状态信息并持续平滑滚动，避免长时间挂机烧屏。")
                .font(.system(size: 12))
                .foregroundStyle(Color.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Toggle("启动局域网服务时自动进入全黑防烧屏模式", isOn: $server.autoEnterBurnInOnStart)
                .font(.system(size: 14))
                .onChange(of: server.autoEnterBurnInOnStart) { _, _ in
                    server.savePreferences()
                }

            Toggle("进入全黑模式时自动将屏幕亮度调至最低（退出恢复）", isOn: $model.burnInDimBrightness)
                .font(.system(size: 14))

            Toggle(isOn: $server.enableBackgroundAudioKeepAlive) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("静音音频保活（防止短时切后台断连）")
                        .font(.system(size: 14))
                    Text("维持零振幅静音流保持 TCP 监听活跃（不影响其他 App 播放）；推理仍需前台 Metal。")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.secondary)
                }
            }
            .disabled(server.isBusy || model.isImportingServerModel)

            Button {
                model.enterBurnInGuard()
            } label: {
                Label("立即开启全黑防烧屏模式（双击退出）", systemImage: "moon.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.black))
                    .foregroundStyle(Color.white)
            }
            .buttonStyle(.plain)
        }
        .padding(16)
        .background(cardBackground)
    }

    // MARK: - 3. 模型、64K 以内上下文与 Low Think 配置

    private var modelSelectionCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("开放模型与参数（支持 4B / 8B GGUF）")
                    .font(.system(size: 16, weight: .semibold))
                Spacer()
                Button {
                    showFileImporter = true
                } label: {
                    Label("导入 GGUF", systemImage: "folder.badge.plus")
                        .font(.system(size: 13, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
                .disabled(server.isBusy || model.isImportingServerModel)
            }

            Text("服务模型请导入或放到 Documents/ServerModels，避免被自动选作翻译模型。服务运行时保持常亮。")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if server.availableModels.isEmpty {
                Text("暂无 .gguf 文件，请先导入模型。")
                    .font(.system(size: 13))
                    .foregroundStyle(Color.secondary)
            } else {
                VStack(spacing: 8) {
                    ForEach(server.availableModels) { entry in
                        let isSelected = (server.selectedModelName == entry.name)
                        Button {
                            server.selectedModelName = entry.name
                            server.savePreferences()
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.name)
                                        .font(.system(size: 14, weight: .medium))
                                        .foregroundStyle(Color.primary)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                    Text(entry.displaySize)
                                        .font(.system(size: 12))
                                        .foregroundStyle(Color.secondary)
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(isSelected
                                      ? Color.accentColor.opacity(colorScheme == .dark ? 0.22 : 0.10)
                                      : Color(.tertiarySystemBackground)))
                        }
                        .buttonStyle(.plain)
                        .disabled(server.isBusy || model.isImportingServerModel)
                    }
                }

                if let selectedEntry = server.availableModels.first(where: { $0.name == server.selectedModelName }) {
                    let assessment = diagnostics.memoryAssessment(forModelBytes: selectedEntry.sizeBytes,
                                                                  contextLength: server.contextLength)
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: assessment.level == "高风险" ? "exclamationmark.triangle.fill" : "memorychip")
                            .foregroundStyle(assessment.level == "高风险" ? Color.orange : Color.secondary)
                            .padding(.top, 2)
                        Text("内存评估（\(assessment.level)）：\(assessment.detail)")
                            .font(.system(size: 12))
                            .foregroundStyle(assessment.level == "高风险" ? Color.orange : Color.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("上下文长度（n_ctx，上限 64K）")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.secondary)
                    Spacer()
                    Text("\(server.contextLength) tok")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color.primary)
                }

                HStack(spacing: 6) {
                    ForEach(LANServerManager.contextPresets, id: \.value) { preset in
                        let selected = (server.contextLength == preset.value)
                        Button {
                            server.selectContextLength(preset.value)
                        } label: {
                            Text(preset.label)
                                .font(.system(size: 12, weight: selected ? .semibold : .medium))
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(selected ? Color.accentColor : Color(.tertiarySystemBackground)))
                                .foregroundStyle(selected ? Color.white : Color.primary)
                        }
                        .buttonStyle(.plain)
                        .disabled(server.isBusy || model.isImportingServerModel)
                    }
                }

                HStack(spacing: 8) {
                    Text("自定义：")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.secondary)
                    TextField("2048–65536 或如 12k", text: $server.customContextText)
                        .keyboardType(.asciiCapable)
                        .font(.system(size: 13, design: .monospaced))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color(.tertiarySystemBackground)))
                        .disabled(server.isBusy || model.isImportingServerModel)
                        .onSubmit {
                            server.applyCustomContextText()
                        }
                    Button("应用") {
                        server.applyCustomContextText()
                    }
                    .font(.system(size: 13, weight: .medium))
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                    .disabled(server.isBusy || model.isImportingServerModel)
                }

                Text("iPad 推荐 8K（8192）或 16K（16384），兼顾速度与 KV Cache 内存；长文档可设至 32K–64K（65536 上限，8B 模型开 64K 对 16 GB 内存仍较吃紧，建议按上方内存评估调整）。")
                    .font(.system(size: 11))
                    .foregroundStyle(Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("默认思考模式（Low Think 预算）")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.secondary)
                Picker("思考模式", selection: $server.thinkMode) {
                    ForEach(ServerThinkMode.allCases) { mode in
                        Text(mode.shortTitle).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: server.thinkMode) { _, _ in
                    server.updateLiveSettingsIfRunning()
                }
                Text("Low Think 在 C 层限制思考不超过 256 token，到上限自动注入 </think> 转入最终回答；请求体里也可通过 reasoning.effort 逐次覆盖。")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("默认最大输出")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.secondary)
                Picker("最大输出", selection: $server.defaultMaxOutputTokens) {
                    ForEach(maxOutChoices, id: \.self) { val in
                        Text("\(val)").tag(val)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: server.defaultMaxOutputTokens) { _, _ in
                    server.updateLiveSettingsIfRunning()
                }
            }

            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("监听端口")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.secondary)
                    TextField("8080", text: $server.portText)
                        .keyboardType(.numberPad)
                        .font(.system(size: 14, design: .monospaced))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color(.tertiarySystemBackground)))
                        .disabled(server.isBusy || model.isImportingServerModel)
                }
                .frame(width: 110)

                VStack(alignment: .leading, spacing: 4) {
                    Text("可选 API Key（留空不校验）")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.secondary)
                    TextField("sk-local-...", text: $server.apiKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .font(.system(size: 14, design: .monospaced))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color(.tertiarySystemBackground)))
                        .onChange(of: server.apiKey) { _, _ in
                            server.updateLiveSettingsIfRunning()
                        }
                }
            }

            Toggle(isOn: $server.unloadTranslatorWhenSeparateModel) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("启动服务时释放翻译模型（推荐 4B/8B 开启）")
                        .font(.system(size: 14, weight: .medium))
                    Text("腾出 1.3–2 GB 内存给大模型与长上下文 KV Cache，停止服务后自动恢复翻译模型。")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.secondary)
                }
            }
            .disabled(server.isBusy || model.isImportingServerModel)
        }
        .padding(16)
        .background(cardBackground)
    }

    // MARK: - 4. 长程任务与锁屏可实现性探测

    private var longRunProbeCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("长程任务与锁屏可实现性探测")
                .font(.system(size: 16, weight: .semibold))

            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("热状态")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.secondary)
                    Text(diagnostics.thermalStateText)
                        .font(.system(size: 13, weight: .medium))
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text("剩余可用内存")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.secondary)
                    Text(diagnostics.availableMemoryText)
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                }
            }

            Text(diagnostics.probeSummary)
                .font(.system(size: 13))
                .foregroundStyle(Color.primary)
                .fixedSize(horizontal: false, vertical: true)

            if diagnostics.isProbeRunning {
                HStack(spacing: 12) {
                    Text("已运行 \(diagnostics.probeElapsedSeconds) s")
                    Text("后台 \(diagnostics.probeBackgroundSeconds) s")
                    Text("锁屏 \(diagnostics.probeLockSeconds) s")
                    Text(String(format: "最大间隔 %.1f s", diagnostics.probeMaxGapSeconds))
                }
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Color.secondary)
            }

            HStack(spacing: 10) {
                Button {
                    if diagnostics.isProbeRunning {
                        diagnostics.stopProbe()
                    } else {
                        diagnostics.startProbe()
                    }
                } label: {
                    Label(diagnostics.isProbeRunning ? "停止并生成探测结论" : "开始锁屏保活探针",
                          systemImage: diagnostics.isProbeRunning ? "stop.circle.fill" : "waveform.path.ecg")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(diagnostics.isProbeRunning ? Color.orange : Color(.tertiarySystemBackground)))
                        .foregroundStyle(diagnostics.isProbeRunning ? Color.white : Color.primary)
                }
                .buttonStyle(.plain)

                Button {
                    copyWithFeedback(diagnostics.fullProbeReport, tag: "probe")
                } label: {
                    Label(copiedTag == "probe" ? "已复制" : "复制报告",
                          systemImage: copiedTag == "probe" ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 14, weight: .medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color(.tertiarySystemBackground)))
                        .foregroundStyle(Color.primary)
                }
                .buttonStyle(.plain)
            }

            if !diagnostics.probeLogLines.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(diagnostics.probeLogLines.suffix(6), id: \.self) { line in
                        Text(line)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Color.secondary)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(.tertiarySystemBackground)))
            }
        }
        .padding(16)
        .background(cardBackground)
    }

    // MARK: - 5. 服务日志

    private var serverLogCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("局域网服务日志（最近）")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color.secondary)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(server.recentLogs.suffix(10), id: \.self) { line in
                    Text(line)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground)
    }

    // MARK: - 样式与工具

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(Color(.secondarySystemBackground))
    }

    private func copyWithFeedback(_ text: String, tag: String) {
        UIPasteboard.general.string = text
        copiedTag = tag
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if copiedTag == tag {
                copiedTag = ""
            }
        }
    }
}
