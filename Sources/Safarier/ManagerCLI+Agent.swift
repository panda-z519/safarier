import Foundation
import SafarierCore

extension ManagerCLI {
    // MARK: - agent

    static func runAgent(_ workspace: SafarierWorkspace, subcommand: String?, arguments: [String]) throws -> Int32 {
        switch subcommand {
        case "skill":
            print(AgentSkillGuide.markdown)
            return 0
        case "install-skill":
            for target in try AgentSkillGuide.install() { print(L10n.text("已安装 Skill：%@", target.path)) }
            return 0
        case "spaces":
            return try listAgentSpaces(workspace)
        case "open":
            let args = try ParsedArguments(arguments, flags: ["--background", "--new-tab"])
            return try agentOpen(workspace, args)
        case "snapshot":
            let args = try ParsedArguments(arguments)
            let profile = try resolveProfile(workspace, try args.positional(0, name: "PROFILE_ID_OR_NAME"))
            let response = try sendAgentRequest(
                workspace,
                profile: profile,
                request: AgentRequest(action: .snapshot, tab: try parseTabOption(args))
            )
            if let formatted = response.snapshot?.formatted {
                print(formatted)
            }
            return 0
        case "click":
            let args = try ParsedArguments(arguments)
            let profile = try resolveProfile(workspace, try args.positional(0, name: "PROFILE_ID_OR_NAME"))
            let target = try args.positional(1, name: "REF_OR_SELECTOR")
            let response = try sendAgentRequest(
                workspace,
                profile: profile,
                request: AgentRequest(action: .click, tab: try parseTabOption(args), target: target)
            )
            print(response.message ?? "clicked \(target)")
            return 0
        case "fill":
            let args = try ParsedArguments(arguments)
            let profile = try resolveProfile(workspace, try args.positional(0, name: "PROFILE_ID_OR_NAME"))
            let target = try args.positional(1, name: "REF_OR_SELECTOR")
            let text = try args.positional(2, name: "TEXT")
            let response = try sendAgentRequest(
                workspace,
                profile: profile,
                request: AgentRequest(action: .fill, tab: try parseTabOption(args), target: target, value: text)
            )
            print(response.message ?? "filled \(target)")
            return 0
        case "type", "wait", "click-xy", "focus":
            let args = try ParsedArguments(arguments)
            let profile = try resolveProfile(workspace, try args.positional(0, name: "PROFILE_ID_OR_NAME"))
            var request = AgentRequest(action: .focus, tab: try parseTabOption(args))
            switch subcommand {
            case "type":
                request.action = .type
                request.target = try args.positional(1, name: "REF_OR_SELECTOR")
                request.value = try args.positional(2, name: "TEXT")
                request.delayMs = try numericOption(args, name: "--delay-ms", defaultValue: 30, range: 0...1000)
            case "wait":
                request.action = .wait
                request.target = try args.positional(1, name: "SELECTOR_OR_TEXT")
                request.timeoutMs = try numericOption(args, name: "--timeout-ms", defaultValue: 10000, range: 0...60000)
            case "click-xy":
                request.action = .clickXY
                guard let x = Double(try args.positional(1, name: "X")), x.isFinite,
                      let y = Double(try args.positional(2, name: "Y")), y.isFinite else {
                    throw CLIError(L10n.text("X / Y 必须是有限数字（网页视口坐标）"))
                }
                request.x = x
                request.y = y
                request.delayMs = try numericOption(args, name: "--hold-ms", defaultValue: 0, range: 0...15000)
            default: break
            }
            var timeout: TimeInterval = 15
            if request.action == .wait {
                timeout = (request.timeoutMs ?? 10000) / 1000 + 5
            } else if request.action == .type {
                let count = Double(request.value?.count ?? 0)
                timeout += count * (request.delayMs ?? 30) / 1000
            } else if request.action == .clickXY {
                timeout += (request.delayMs ?? 0) / 1000
            }
            let response = try sendAgentRequest(workspace, profile: profile, request: request, timeout: timeout)
            print(response.evalResultJSON ?? response.message ?? "ok")
            return 0
        case "eval":
            let args = try ParsedArguments(arguments)
            let profile = try resolveProfile(workspace, try args.positional(0, name: "PROFILE_ID_OR_NAME"))
            let code = try args.positional(1, name: "JS_CODE")
            let response = try sendAgentRequest(
                workspace,
                profile: profile,
                request: AgentRequest(action: .eval, tab: try parseTabOption(args), script: code)
            )
            print(response.evalResultJSON ?? "null")
            return 0
        case "screenshot":
            let args = try ParsedArguments(arguments)
            let profile = try resolveProfile(workspace, try args.positional(0, name: "PROFILE_ID_OR_NAME"))
            let outputPath = URL(fileURLWithPath: try args.positional(1, name: "OUTPUT_PATH")).standardizedFileURL.path
            let response = try sendAgentRequest(
                workspace,
                profile: profile,
                request: AgentRequest(action: .screenshot, tab: try parseTabOption(args), outputPath: outputPath)
            )
            print(response.screenshotPath ?? outputPath)
            return 0
        case "tab-list":
            let args = try ParsedArguments(arguments)
            let profile = try resolveProfile(workspace, try args.positional(0, name: "PROFILE_ID_OR_NAME"))
            let response = try sendAgentRequest(workspace, profile: profile, request: AgentRequest(action: .tabs))
            printAgentTabs(response.tabs ?? [])
            return 0
        case "tab-new":
            let args = try ParsedArguments(arguments)
            let profile = try resolveProfile(workspace, try args.positional(0, name: "PROFILE_ID_OR_NAME"))
            let url = args.positionals.count > 1 ? args.positionals[1] : args.value("--url")
            let response = try sendAgentRequest(workspace, profile: profile, request: AgentRequest(action: .tabNew, url: url))
            printAgentTabs(response.tabs ?? [])
            return 0
        case "tab-close":
            let args = try ParsedArguments(arguments)
            let profile = try resolveProfile(workspace, try args.positional(0, name: "PROFILE_ID_OR_NAME"))
            let tab = try parseTabOption(args) ?? (args.positionals.count > 1 ? Int(args.positionals[1]) : nil)
            let response = try sendAgentRequest(workspace, profile: profile, request: AgentRequest(action: .tabClose, tab: tab))
            printAgentTabs(response.tabs ?? [])
            return 0
        default:
            throw CLIError(L10n.text(
                "未知 agent 子命令：%@（可用 skill、install-skill、spaces、open、snapshot、click、fill、type、click-xy、wait、focus、eval、screenshot、tab-list、tab-new、tab-close）",
                subcommand ?? L10n.text("(空)")
            ))
        }
    }

    private static func numericOption(_ args: ParsedArguments, name: String, defaultValue: Double, range: ClosedRange<Double>) throws -> Double {
        guard let raw = args.value(name) else { return defaultValue }
        guard let value = Double(raw), value.isFinite, range.contains(value) else {
            throw CLIError(L10n.text("%@ 必须在 %lf...%lf 之间", name, range.lowerBound, range.upperBound))
        }
        return value
    }

    private static func listAgentSpaces(_ workspace: SafarierWorkspace) throws -> Int32 {
        let rows = try workspace.profiles.all().map { profile -> [String] in
            let running = workspace.isRunning(profile.id)
            var tabsSummary = "-"
            if running,
               let response = try? AgentIPCClient.send(AgentRequest(action: .tabs), to: workspace.agentSocketURL(for: profile.id), timeout: 1.5),
               let tabs = response.tabs {
                let activeTitle = tabs.first(where: \.isActive)?.title ?? tabs.first?.title ?? ""
                tabsSummary = "\(tabs.count) tabs" + (activeTitle.isEmpty ? "" : " (\(activeTitle))")
            }
            return [
                profile.id.uuidString,
                profile.name,
                profile.mode.rawValue,
                running ? "running" : "stopped",
                tabsSummary,
            ]
        }
        printTable(["ID", "NAME", "MODE", "STATE", "TABS"], rows)
        return 0
    }

    private static func agentOpen(_ workspace: SafarierWorkspace, _ args: ParsedArguments) throws -> Int32 {
        let profile = try resolveProfile(workspace, try args.positional(0, name: "PROFILE_ID_OR_NAME"))
        let urlString = args.positionals.count > 1 ? args.positionals[1] : args.value("--url")
        let socketURL = workspace.agentSocketURL(for: profile.id)
        if !workspace.isRunning(profile.id) {
            let startURL = try urlString.map(parseURL)
            _ = try workspace.launch(profile, url: startURL, background: true)
            _ = try AgentIPCClient.waitUntilReady(socketURL: socketURL, timeout: 12)
            print(L10n.text("已在后台启动环境「%@」（%@）", profile.name, profile.id.uuidString))
            return 0
        }
        let response = try sendAgentRequest(
            workspace,
            profile: profile,
            request: AgentRequest(action: .open, url: urlString, newTab: args.flag("--new-tab"))
        )
        print(response.message ?? "opened")
        return 0
    }

    private static func parseTabOption(_ args: ParsedArguments) throws -> Int? {
        guard let raw = args.value("--tab") else { return nil }
        guard let tab = Int(raw), tab >= 1 else { throw CLIError(L10n.text("--tab 必须是大于等于 1 的整数：%@", raw)) }
        return tab
    }

    private static func sendAgentRequest(_ workspace: SafarierWorkspace, profile: Profile, request: AgentRequest, timeout: TimeInterval = 15) throws -> AgentResponse {
        let socketURL = workspace.agentSocketURL(for: profile.id)
        let response = try AgentIPCClient.send(request, to: socketURL, timeout: timeout)
        guard response.ok else {
            throw CLIError(response.error ?? L10n.text("Agent 请求执行失败"))
        }
        return response
    }

    private static func printAgentTabs(_ tabs: [AgentTabInfo]) {
        let rows = tabs.map { tab in
            ["\(tab.index)", tab.isActive ? "*" : "", tab.title, tab.url]
        }
        printTable(["TAB", "ACTIVE", "TITLE", "URL"], rows)
    }
}
