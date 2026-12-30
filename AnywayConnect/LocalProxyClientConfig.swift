import Foundation

// The examples Profiles ▸ Proxy offers for the Local VPN proxy, one per
// tool. Foundation only and pure (tool + port → text), so the unit harness can check
// every snippet without AppKit. `<host>` is a placeholder the user replaces; no snippet
// names a real host.
//
//   shell    curl's ALL_PROXY / https_proxy / http_proxy / no_proxy (curl.se/docs/manpage.html)
//   git      http.proxy and http.<url>.proxy (git-scm.com/docs/git-config#Documentation/git-config.txt-httpproxy)
//   ssh      ProxyCommand with macOS's nc -X 5 -x (man nc, man ssh_config)
//   curl     --socks5-hostname and -x socks5h:// (curl.se/docs/manpage.html)
//   extension  ZeroOmega / Proxy SwitchyOmega's SOCKS5 Proxy Profile (Chrome, Edge, Firefox)
//   firefox    Firefox's own Network Settings: SOCKS v5 with Proxy DNS
//
// Grouped by how the tool is set up: browsers first, then the command line.
enum LocalProxyClient: String, CaseIterable {
    case browserExtension = "extension", firefox, shell, git, ssh, curl

    static let defaultClient: LocalProxyClient = .browserExtension

    /// A saved choice, including the "chrome" an earlier build saved for the extension.
    /// The removed "system" entry is nil, so the sheet opens on the default.
    init?(saved: String) {
        if saved == "chrome" { self = .browserExtension; return }
        self.init(rawValue: saved)
    }

    /// The first entry of the command-line group gets a separator above it.
    var startsGroup: Bool { self == .shell }

    var title: String {
        switch self {
        case .browserExtension: return "ZeroOmega / SwitchyOmega"
        case .firefox:          return "Firefox (built-in)"
        case .shell:            return "Shell environment"
        case .git:              return "Git"
        case .ssh:              return "SSH"
        case .curl:             return "curl"
        }
    }

    /// One line saying where the snippet goes.
    var destination: String {
        switch self {
        case .browserExtension: return "Chrome, Edge or Firefox: in the extension's Options page"
        case .firefox:          return "In Firefox: Settings ▸ General ▸ Network Settings ▸ Settings…"
        case .shell:            return "Run in Terminal, or add to ~/.zshrc"
        case .git:              return "Run in Terminal"
        case .ssh:              return "Add the Host block to ~/.ssh/config, or run the last line in Terminal"
        case .curl:             return "Run in Terminal"
        }
    }
}

enum LocalProxyClientConfig {
    static func address(port: Int) -> String { "127.0.0.1:\(port)" }
    /// socks5h: the proxy resolves names, on the VPN's DNS or the physical network's,
    /// as the rule for the name decides.
    static func proxyURL(port: Int) -> String { "socks5h://\(address(port: port))" }

    static func snippet(for client: LocalProxyClient, port: Int) -> String {
        let addr = address(port: port)
        let url = proxyURL(port: port)
        switch client {
        case .shell:
            // curl reads http_proxy only in lower case; the others in either case.
            return """
            # curl, git and other libcurl tools read these, and fail while the proxy is off.
            # Tools that ignore them go direct. Some read https_proxy but can't use socks5h://
            # and fail (Python requests and pip without PySocks).
            export ALL_PROXY=\(url)
            export https_proxy=\(url)
            export http_proxy=\(url)
            export no_proxy=localhost,127.0.0.1,::1
            """
        case .git:
            return """
            # Every HTTPS remote:
            git config --global http.proxy \(url)
            # Or only remotes on one host:
            git config --global http.https://<host>/.proxy \(url)
            # SSH remotes (git@<host>:…) use the SSH example.
            """
        case .ssh:
            // macOS's nc: -X 5 speaks SOCKS5 and passes the host name to the proxy.
            return """
            Host <host>
                ProxyCommand nc -X 5 -x \(addr) %h %p

            ssh -o ProxyCommand='nc -X 5 -x \(addr) %h %p' <host>
            """
        case .curl:
            return """
            curl --socks5-hostname \(addr) https://<host>/
            # or
            curl -x \(url) https://<host>/
            """
        case .browserExtension:
            return """
            1. New profile ▸ Proxy Profile.
            2. Protocol SOCKS5, Server 127.0.0.1, Port \(port).
            3. Apply changes, then choose the profile from the extension's icon.

            The Proxy tab's rules decide what goes through the VPN.
            """
        case .firefox:
            return """
            Manual proxy configuration:
              SOCKS Host 127.0.0.1, Port \(port), SOCKS v5
              ✓ Proxy DNS when using SOCKS v5

            The Proxy tab's rules decide what goes through the VPN.
            """
        }
    }
}
