import SwiftUI
import JavaScriptCore
import UIKit
import Combine

/// 服务端驱动 UI（SDUI）
///
/// 这一层的存在理由：iOS 每改一点都要重新编译 + 签名 + 安装，太慢。
/// 现在页面是一个 JSON 组件树，App 只负责按 type 渲染、按 action 执行，
/// 所以「加一个页面 / 修一处读数映射 / 调一下排版」都只需要改服务端数据。
///
/// 边界（必须清楚）：
///   - 能改：页面结构、字段映射、文案、数据来源、跳转、按钮行为、显示逻辑
///   - 不能改：SwiftUI 没实现的组件类型、原生手势层、系统权限相关流程
struct DynamicPagesConstants {
    static let cacheFile = "dynamic-ui.json"
}

// MARK: - 页面仓库

final class DynamicPagesStore: ObservableObject {
    static let shared = DynamicPagesStore()

    @Published var pages: [[String: Any]] = []
    @Published var config: [String: Any] = [:]
    @Published var loading = false
    @Published var error: String?

    private var version: Int = 0
    private var loadedOnce = false

    private var cacheURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent(DynamicPagesConstants.cacheFile)
    }

    /// 启动即有内容：先读缓存，再拉新版本
    func loadIfNeeded() async {
        if loadedOnce { return }
        loadCache()
        await refresh()
        loadedOnce = true
    }

    func refresh() async {
        loading = true
        defer { loading = false }
        do {
            let (body, _) = try await SmsForwarderAPI.shared.fetchDynamicUI()
            guard let body, let data = body["data"] as? [String: Any] else { return }
            let newVersion = (data["version"] as? NSNumber)?.intValue ?? 0
            if newVersion == version, !pages.isEmpty { return }
            if let list = data["pages"] as? [[String: Any]] {
                pages = list
            }
            if let cfg = data["config"] as? [String: Any] {
                config = cfg
            }
            version = newVersion
            error = nil
            saveCache(data)
        } catch {
            // 拉不到就用缓存，离线也能用
            self.error = error.localizedDescription
        }
    }

    func page(key: String) -> [String: Any]? {
        pages.first { ($0["key"] as? String) == key }
    }

    private func saveCache(_ data: [String: Any]) {
        guard let url = cacheURL, let raw = try? JSONSerialization.data(withJSONObject: data) else { return }
        try? raw.write(to: url)
    }

    private func loadCache() {
        guard let url = cacheURL,
              let raw = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else { return }
        if let list = obj["pages"] as? [[String: Any]] { pages = list }
        if let cfg = obj["config"] as? [String: Any] { config = cfg }
        version = (obj["version"] as? NSNumber)?.intValue ?? 0
    }
}

// MARK: - 表达式求值

/// 页面里的 `{{ ... }}` 用 JavaScriptCore 跑，服务端可以写任意映射表达式：
/// `{{ data.ls.entries.length }}`、`{{ (item.size / 1024).toFixed(1) + ' KB' }}`
enum UIExpr {
    private static let ctx: JSContext? = {
        let c = JSContext()
        c?.exceptionHandler = { _, _ in }
        return c
    }()

    static func evaluate(_ expr: String, vars: [String: Any], data: [String: Any], item: Any?) -> Any? {
        guard let ctx else { return nil }
        ctx.setObject(vars, forKeyedSubscript: "vars" as NSString)
        ctx.setObject(data, forKeyedSubscript: "data" as NSString)
        if let item {
            ctx.setObject(item, forKeyedSubscript: "item" as NSString)
        } else {
            ctx.setObject(NSNull(), forKeyedSubscript: "item" as NSString)
        }
        let js = "(function(){try{return (" + expr + ")}catch(e){return null}})()"
        guard let v = ctx.evaluateScript(js), !v.isUndefined, !v.isNull else { return nil }
        return v.toObject()
    }

    /// 把字符串里的所有 {{ ... }} 替换掉
    static func template(_ raw: String, vars: [String: Any], data: [String: Any], item: Any?) -> String {
        guard raw.contains("{{") else { return raw }
        var out = ""
        var rest = Substring(raw)
        while let open = rest.range(of: "{{") {
            out += rest[..<open.lowerBound]
            let after = rest[open.upperBound...]
            guard let close = after.range(of: "}}") else {
                out += rest[open.lowerBound...]
                return out
            }
            let expr = String(after[..<close.lowerBound])
            out += stringify(evaluate(expr, vars: vars, data: data, item: item))
            rest = after[close.upperBound...]
        }
        out += rest
        return out
    }
}

/// 任意 JSON 值 → 展示字符串（去掉 Double 的 .0）
func stringify(_ v: Any?) -> String {
    switch v {
    case nil, is NSNull: return ""
    case let s as String: return s
    case let b as Bool: return b ? "是" : "否"
    case let n as NSNumber:
        let d = n.doubleValue
        if d == d.rounded(), abs(d) < 1e15 {
            return String(n.int64Value)
        }
        return String(format: "%.2f", d)
    case let arr as [Any]:
        return arr.map { stringify($0) }.joined(separator: "、")
    case let dict as [String: Any]:
        if let s = try? JSONSerialization.data(withJSONObject: dict),
           let t = String(data: s, encoding: .utf8) {
            return t
        }
        return ""
    default:
        return String(describing: v!)
    }
}

// MARK: - 结果缓存（断网/弱网秒开的关键）

/// 每个页面每个 `as` 键的最后一次成功结果，落盘到 Caches。
///
/// 目的不是「离线可用」这么虚，而是：进页面立刻有数字，不用等网络。
/// 网络回来后再静默覆盖，用户只会看到数值跳一下，不会看到空白和转圈。
final class UIDataCache {
    static let shared = UIDataCache()

    private var store: [String: [String: Any]] = [:]
    private let queue = DispatchQueue(label: "uidatacache.io", qos: .utility)
    private let fileURL: URL? = FileManager.default
        .urls(for: .cachesDirectory, in: .userDomainMask).first?
        .appendingPathComponent("dynamic-ui-results.json")

    private init() {
        guard let url = fileURL,
              let raw = try? Data(contentsOf: url),
              let any = try? JSONSerialization.jsonObject(with: raw),
              let obj = any as? [String: [String: Any]] else { return }
        store = obj
    }

    func snapshot(pageKey: String) -> [String: Any] {
        store[pageKey] ?? [:]
    }

    func merge(pageKey: String, key: String, value: Any) {
        guard !pageKey.isEmpty, JSONSerialization.isValidJSONObject(value) || value is String || value is NSNumber else {
            // 非 JSON 友好的值（极少见）只留在内存里
            return
        }
        var page = store[pageKey] ?? [:]
        page[key] = value
        store[pageKey] = page
        persist()
    }

    private func persist() {
        let snapshot = store
        let url = fileURL
        queue.async {
            guard let url, let raw = try? JSONSerialization.data(withJSONObject: snapshot) else { return }
            try? raw.write(to: url, options: .atomic)
        }
    }
}

// MARK: - 页面运行时

final class PageRuntime: ObservableObject {
    @Published var vars: [String: Any]
    @Published var results: [String: Any] = [:]
    @Published var busy = false
    @Published var toast: String?
    @Published var goTo: String?
    /// true 表示当前显示的是上次缓存的数据，还没连上服务端刷新
    @Published var showingCache = false
    /// 后台刷新中（有缓存时不遮内容）
    @Published var refreshing = false
    @Published var lastError: String?

    let page: [String: Any]
    let pageKey: String

    init(page: [String: Any]) {
        self.page = page
        self.pageKey = (page["key"] as? String) ?? ""
        self.vars = page["vars"] as? [String: Any] ?? [:]
        // 关键：先把上次落盘的接口结果铺上去，网络再差也是秒开，随后后台悄悄刷新
        let cached = UIDataCache.shared.snapshot(pageKey: self.pageKey)
        self._results = Published(initialValue: cached)
        self.showingCache = !cached.isEmpty
    }

    func start() async {
        refreshing = true
        if results.isEmpty { busy = true }
        await run(page["onLoad"] as? [Any] ?? [])
        busy = false
        refreshing = false
    }

    func run(_ actions: [Any], item: Any? = nil) async {
        for raw in actions {
            guard let a = raw as? [String: Any] else { continue }
            await step(a, item: item)
        }
    }

    private func step(_ a: [String: Any], item: Any?) async {
        if let set = a["setVar"] as? [String: Any] {
            for (k, raw) in set {
                vars[k] = eval(raw, item: item)
            }
        }
        if let path = a["call"] as? String {
            busy = true
            let body = evalDict(a["body"] as? [String: Any], item: item)
            let key = a["as"] as? String ?? path
            do {
                let res = try await SmsForwarderAPI.shared.proxyRaw(path: path, body: body)
                let value = res["data"] ?? res
                results[key] = value
                // 成功一次就落盘，下次（哪怕断网）直接拿来先用
                UIDataCache.shared.merge(pageKey: pageKey, key: key, value: value)
                showingCache = false
                lastError = nil
            } catch {
                lastError = error.localizedDescription
                if results[key] == nil {
                    toast = "网络不太好，稍后自动重试"
                } else {
                    toast = "显示的是上次的数据"
                }
            }
            busy = false
        }
        if let tpl = a["toast"] as? String {
            toast = eval(tpl, item: item) as? String ?? tpl
        }
        if let urlStr = a["openURL"] as? String,
           let url = URL(string: eval(urlStr, item: item) as? String ?? urlStr) {
            await MainActor.run { UIApplication.shared.open(url) }
        }
        if let nav = a["navigate"] as? String {
            goTo = nav
        }
        if a["reload"] as? Bool == true {
            await start()
        }
    }

    // 取值：带 {{ }} 就当表达式，否则原样
    func eval(_ raw: Any?, item: Any?) -> Any? {
        guard let raw else { return nil }
        if let s = raw as? String {
            let trimmed = s.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("{{"), trimmed.hasSuffix("}}") {
                let expr = String(trimmed.dropFirst(2).dropLast(2))
                return UIExpr.evaluate(expr, vars: vars, data: results, item: item)
            }
            return UIExpr.template(s, vars: vars, data: results, item: item)
        }
        return raw
    }

    func str(_ raw: Any?, item: Any? = nil) -> String {
        stringify(eval(raw, item: item))
    }

    func num(_ raw: Any?, item: Any? = nil) -> Double {
        if let n = eval(raw, item: item) as? NSNumber { return n.doubleValue }
        if let s = eval(raw, item: item) as? String { return Double(s) ?? 0 }
        return 0
    }

    func arr(_ raw: Any?, item: Any? = nil) -> [[String: Any]] {
        if let v = eval(raw, item: item) as? [[String: Any]] { return v }
        if let v = eval(raw, item: item) as? [Any] {
            return v.compactMap { $0 as? [String: Any] }
        }
        return []
    }

    private func evalDict(_ d: [String: Any]?, item: Any? = nil) -> [String: Any] {
        guard let d else { return [:] }
        var out: [String: Any] = [:]
        for (k, v) in d {
            if let nested = v as? [String: Any] {
                out[k] = evalDict(nested, item: item)
            } else {
                out[k] = eval(v, item: item) ?? NSNull()
            }
        }
        return out
    }
}

// MARK: - 页面列表

struct DynamicPagesView: View {
    @ObservedObject private var store = DynamicPagesStore.shared
    @State private var path: [String] = []

    var body: some View {
        NavigationStack(path: $path) {
            ZStack {
                AuroraBackground()
                ScrollView {
                    VStack(spacing: 12) {
                        if store.pages.isEmpty {
                            emptyState
                        } else {
                            ForEach(Array(store.pages.enumerated()), id: \.offset) { _, page in
                                NavigationLink(value: page["key"] as? String ?? "") {
                                    pageRow(page)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(Theme.pagePadding)
                }
                .refreshable { await store.refresh() }
            }
            .navigationTitle("功能页")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: String.self) { key in
                if let page = store.page(key: key) {
                    DynamicPageView(page: page, path: $path)
                } else {
                    Text("页面不存在").foregroundStyle(.secondary)
                }
            }
        }
        .task {
            await store.loadIfNeeded()
            // 列表是空的就再强制拉一次：网络刚恢复、或首屏那次请求超时的情况都能自愈
            if store.pages.isEmpty { await store.refresh() }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: store.error == nil ? "square.stack.3d.up.slash" : "wifi.exclamationmark")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(store.error == nil ? Color.secondary : Theme.danger)
            Text(store.error == nil ? "还没有下发页面" : "拉取页面失败")
                .font(.headline)
            if let err = store.error {
                // 把真实原因放出来，别让「空列表」看着像服务端没配
                Text(err)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            } else {
                Text("服务端 `PUT /api/client/ui` 推一版页面，这里立刻出现，不用重新安装 App。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            Button {
                Task { await store.refresh() }
            } label: {
                Label("重新加载", systemImage: "arrow.clockwise")
                    .font(.footnote.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.accent)
            .disabled(store.loading)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 60)
    }

    private func pageRow(_ page: [String: Any]) -> some View {
        HStack(spacing: 12) {
            Image(systemName: (page["icon"] as? String) ?? "square.grid.2x2")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 38, height: 38)
                .background(Theme.accentGradient, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text((page["title"] as? String) ?? (page["key"] as? String) ?? "未命名")
                    .font(.headline)
                Text((page["key"] as? String) ?? "")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .glassCard(radius: 16, padding: 12)
    }
}

// MARK: - 单页渲染

struct DynamicPageView: View {
    let page: [String: Any]
    @Binding var path: [String]
    @StateObject private var rt: PageRuntime

    init(page: [String: Any], path: Binding<[String]>) {
        self.page = page
        self._path = path
        _rt = StateObject(wrappedValue: PageRuntime(page: DynamicPageView.normalize(page)))
    }

    /// 服务端一个页面可以是两种形态，都兼容：
    ///   1) body 直接是组件数组
    ///   2) body 是 {vars, onLoad, body:[...]} 对象（推荐，能带初始变量和加载动作）
    static func normalize(_ page: [String: Any]) -> [String: Any] {
        var out: [String: Any]
        if let dict = page["body"] as? [String: Any] {
            out = dict
        } else if let arr = page["body"] as? [[String: Any]] {
            out = ["body": arr]
        } else {
            out = ["body": [Any]()]
        }
        out["key"] = page["key"] ?? ""
        if out["title"] == nil { out["title"] = page["title"] ?? "" }
        return out
    }

    var body: some View {
        ZStack {
            AuroraBackground()
            ScrollView {
                VStack(spacing: 12) {
                    // 有缓存但还在后台刷新：一条很轻的提示，不挡内容
                    if rt.showingCache && rt.refreshing {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text("正在同步最新数据…")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                    }
                    ForEach(Array(nodes.enumerated()), id: \.offset) { _, node in
                        DynamicNodeView(node: node, rt: rt, path: $path, item: nil)
                    }
                }
                .padding(Theme.pagePadding)
            }
            .refreshable { await rt.start() }

            // 完全没有缓存时才会出现这块遮罩，避免「白屏等网络」
            if rt.busy && rt.results.isEmpty {
                VStack(spacing: 10) {
                    ProgressView().controlSize(.large)
                    Text("第一次加载，正在取数据…")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle((page["title"] as? String) ?? "页面")
        .navigationBarTitleDisplayMode(.inline)
        .task { await rt.start() }
        .onChange(of: rt.goTo) { _, key in
            guard let key, !key.isEmpty else { return }
            if DynamicPagesStore.shared.page(key: key) != nil {
                path.append(key)
            }
            rt.goTo = nil
        }
        .overlay(alignment: .bottom) {
            if let toast = rt.toast {
                Text(toast)
                    .font(.caption)
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, 24)
                    .task {
                        try? await Task.sleep(nanoseconds: 2_200_000_000)
                        rt.toast = nil
                    }
            }
        }
    }

    private var nodes: [[String: Any]] {
        (DynamicPageView.normalize(page)["body"] as? [[String: Any]]) ?? []
    }
}

// MARK: - 组件

struct DynamicNodeView: View {
    let node: [String: Any]
    @ObservedObject var rt: PageRuntime
    @Binding var path: [String]
    let item: [String: Any]?

    var body: some View {
        switch (node["type"] as? String) ?? "text" {
        case "section": sectionView
        case "card": cardView
        case "text": textView
        case "stat": statView
        case "row": rowView
        case "list": listView
        case "button": buttonView
        case "input": inputView
        case "divider": Divider().padding(.vertical, 2)
        case "image": imageView
        case "progress": progressView
        case "bars": barsView
        case "spacer": Spacer().frame(height: rt.num(node["height"] ?? 12))
        case "badge": badgeView
        default: textView
        }
    }

    // 通用修饰
    private func txt(_ key: String) -> String { rt.str(node[key], item: item) }

    private var sectionView: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(txt("title")).font(.headline)
            if let sub = node["subtitle"] as? String {
                Text(rt.str(sub, item: item)).font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 4)
    }

    private var cardView: some View {
        VStack(alignment: .leading, spacing: 10) {
            if node["title"] != nil {
                Text(txt("title")).font(.subheadline.weight(.semibold))
            }
            ForEach(Array(((node["children"] as? [[String: Any]]) ?? []).enumerated()), id: \.offset) { _, child in
                DynamicNodeView(node: child, rt: rt, path: $path, item: item)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(radius: 18, padding: 14)
    }

    private var textView: some View {
        Text(txt("text"))
            .font(.system(size: (node["size"] as? NSNumber)?.doubleValue ?? 14))
            .foregroundStyle(color(node["color"]) ?? .primary)
            .frame(maxWidth: .infinity, alignment: align(node["align"]))
    }

    private var statView: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(txt("label")).font(.caption).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(txt("value"))
                    .font(.system(size: (node["size"] as? NSNumber)?.doubleValue ?? 26, weight: .semibold, design: .rounded))
                    .foregroundStyle(color(node["color"]) ?? .primary)
                if let unit = node["unit"] as? String {
                    Text(rt.str(unit, item: item)).font(.caption).foregroundStyle(.secondary)
                }
            }
            if let sub = node["sub"] as? String, !sub.isEmpty {
                Text(rt.str(sub, item: item)).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var rowView: some View {
        HStack(spacing: 10) {
            if let icon = node["icon"] as? String {
                Image(systemName: icon).font(.system(size: 14)).foregroundStyle(Theme.accent).frame(width: 20)
            }
            Text(txt("label")).font(.subheadline)
            Spacer(minLength: 8)
            Text(txt("value"))
                .font(.subheadline.monospaced())
                .foregroundStyle(color(node["color"]) ?? .primary)
                .multilineTextAlignment(.trailing)
        }
        .padding(.vertical, 3)
    }

    private var listView: some View {
        let rows = rt.arr(node["items"], item: item)
        return VStack(alignment: .leading, spacing: 0) {
            if rows.isEmpty {
                Text(rt.str(node["empty"] ?? "暂无数据", item: item))
                    .font(.caption).foregroundStyle(.secondary).padding(.vertical, 8)
            } else {
                ForEach(Array(rows.enumerated()), id: \.offset) { idx, row in
                    Button {
                        if let acts = node["onTap"] as? [Any] {
                            Task { await rt.run(acts, item: row) }
                        }
                    } label: {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(rt.str(node["title"] ?? "name", item: row))
                                    .font(.subheadline)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                if node["subtitle"] != nil {
                                    Text(rt.str(node["subtitle"], item: row))
                                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                            Spacer(minLength: 6)
                            if node["right"] != nil {
                                Text(rt.str(node["right"], item: row))
                                    .font(.caption.monospaced()).foregroundStyle(.secondary)
                            }
                            if node["chevron"] as? Bool == true {
                                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                            }
                        }
                        .padding(.vertical, 7)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if idx < rows.count - 1 { Divider().opacity(0.4) }
                }
            }
        }
    }

    private var buttonView: some View {
        Button {
            Task { await rt.run(node["action"] as? [Any] ?? []) }
        } label: {
            HStack(spacing: 6) {
                if let icon = node["icon"] as? String {
                    Image(systemName: icon).font(.system(size: 14, weight: .semibold))
                }
                Text(txt("text")).font(.subheadline.weight(.semibold))
            }
            .frame(maxWidth: .infinity, minHeight: 42)
        }
        .buttonStyle(.borderedProminent)
        .tint(color(node["tint"]) ?? Theme.accent)
    }

    private var inputView: some View {
        let key = (node["key"] as? String) ?? "input"
        let binding = Binding<String>(
            get: { stringify(rt.vars[key]) },
            set: { rt.vars[key] = $0 }
        )
        return HStack(spacing: 8) {
            if let label = node["label"] as? String {
                Text(rt.str(label, item: item)).font(.subheadline)
            }
            TextField(rt.str(node["placeholder"] ?? "", item: item), text: binding)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
        }
    }

    private var imageView: some View {
        Group {
            if let s = node["src"] as? String, let url = URL(string: rt.str(s, item: item)) {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let img): img.resizable().scaledToFit()
                    default: ProgressView().frame(height: 120)
                    }
                }
            } else if let b64 = node["base64"] as? String,
                      let data = Data(base64Encoded: b64.replacingOccurrences(of: "{{", with: "")),
                      let img = UIImage(data: data) {
                Image(uiImage: img).resizable().scaledToFit()
            } else {
                EmptyView()
            }
        }
        .frame(maxHeight: (node["height"] as? NSNumber)?.doubleValue ?? 220)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var progressView: some View {
        let v = min(1, max(0, rt.num(node["value"], item: item)))
        return VStack(alignment: .leading, spacing: 5) {
            if node["label"] != nil {
                HStack {
                    Text(txt("label")).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Text("\(Int(v * 100))%").font(.caption.monospaced()).foregroundStyle(.secondary)
                }
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.12))
                    Capsule().fill(Theme.accentGradient).frame(width: geo.size.width * v)
                }
            }
            .frame(height: 8)
        }
    }

    private var barsView: some View {
        let rows = rt.arr(node["items"], item: item)
        let maxV = max(1, rows.map { rt.num(node["value"] ?? "value", item: $0) }.max() ?? 1)
        return VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                let v = rt.num(node["value"] ?? "value", item: row)
                HStack(spacing: 8) {
                    Text(rt.str(node["label"] ?? "label", item: row))
                        .font(.caption2).frame(width: 54, alignment: .leading)
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.10))
                            Capsule().fill(Theme.accentGradient)
                                .frame(width: max(3, geo.size.width * CGFloat(v / maxV)))
                        }
                    }
                    .frame(height: 10)
                    Text(stringify(Int(v))).font(.caption2.monospaced()).frame(width: 42, alignment: .trailing)
                }
            }
        }
    }

    private var badgeView: some View {
        Text(txt("text"))
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 9).padding(.vertical, 4)
            .background((color(node["color"]) ?? Theme.accent).opacity(0.16), in: Capsule())
            .foregroundStyle(color(node["color"]) ?? Theme.accent)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func align(_ raw: Any?) -> Alignment {
        switch (raw as? String) ?? "leading" {
        case "center": return .center
        case "trailing": return .trailing
        default: return .leading
        }
    }

    private func color(_ raw: Any?) -> Color? {
        switch (raw as? String) ?? "" {
        case "secondary": return .secondary
        case "red", "danger": return .red
        case "green", "ok": return .green
        case "orange", "warning": return .orange
        case "accent": return Theme.accent
        case "": return nil
        default: return nil
        }
    }
}
