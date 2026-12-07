#!/usr/bin/env python3
"""Build Sources/termio/Resources/command-icons.json: the icon a tab shows for the
program running in it, keyed by command name.

A tool with a brand takes its mark and colour from Simple Icons (CC0, simpleicons.org).
A tool with no brand (grep, htop, make) takes a category glyph, an SF Symbol name.

Usage: scripts/build-command-icons.py <path to an unpacked simple-icons npm package>
  npm pack simple-icons && tar xzf simple-icons-*.tgz   # then pass ./package
"""
import json
import re
import sys
from pathlib import Path

# Category glyphs for tools with no brand of their own. SF Symbol names.
EDITOR = "@pencil.line"
MONITOR = "@gauge.with.dots.needle.67percent"
SEARCH = "@magnifyingglass"
FILES = "@folder"
PAGER = "@doc.text"
NETWORK = "@network"
DOWNLOAD = "@arrow.down.circle"
ARCHIVE = "@archivebox"
DATABASE = "@cylinder.split.1x2"
BUILD = "@hammer"
PACKAGE = "@shippingbox"
TEST = "@checkmark.seal"
SECURITY = "@lock"
MEDIA = "@film"
IMAGE = "@photo"
TIME = "@clock"
DATA = "@curlybraces"
DIFF = "@plus.forwardslash.minus"
REMOTE = "@server.rack"
SYSTEM = "@cpu"
DISK = "@internaldrive"
PROCESS = "@list.bullet.rectangle"
MULTIPLEXER = "@rectangle.split.3x1"
AI = "@sparkles"
WEB = "@globe"
LOGS = "@text.alignleft"
TEXT = "@text.cursor"
CLIPBOARD = "@doc.on.clipboard"
WATCH = "@eye"
DEBUG = "@ladybug"
SHELL = "@chevron.left.forwardslash.chevron.right"

# (commands, brand slug or @category, title). The first command is the tool's id.
TOOLS = [
    # Version control and forges
    ("git", "git", "Git"),
    ("gh", "github", "GitHub CLI"),
    ("glab", "gitlab", "GitLab CLI"),
    ("tea", "gitea", "Gitea CLI"),
    ("hg", "mercurial", "Mercurial"),
    ("svn", "subversion", "Subversion"),
    ("jj jjui", "git", "Jujutsu"),
    ("lazygit", "git", "lazygit"),
    ("tig", "git", "tig"),
    ("gitui", "git", "gitui"),
    ("git-lfs", "git", "Git LFS"),
    ("pre-commit", "precommit", "pre-commit"),
    ("delta", DIFF, "delta"),
    ("difft difftastic", DIFF, "Difftastic"),
    ("diff colordiff sdiff", DIFF, "diff"),
    # Editors
    ("nvim neovim", "neovim", "Neovim"),
    ("vim vi view vimdiff", "vim", "Vim"),
    ("emacs emacsclient", "gnuemacs", "Emacs"),
    ("nano", "gnu", "nano"),
    ("hx helix", EDITOR, "Helix"),
    ("micro", EDITOR, "micro"),
    ("kak kakoune", EDITOR, "Kakoune"),
    ("joe ed ne mg", EDITOR, "Editor"),
    ("subl", "sublimetext", "Sublime Text"),
    ("zed", "zedindustries", "Zed"),
    ("idea", "intellijidea", "IntelliJ IDEA"),
    ("xed", "xcode", "Xcode"),
    # Shells and multiplexers
    ("bash", "gnubash", "Bash"),
    ("zsh", "zsh", "Zsh"),
    ("fish", "fishshell", "fish"),
    ("nu", "nushell", "Nushell"),
    ("pwsh powershell", SHELL, "PowerShell"),
    ("tmux", "tmux", "tmux"),
    ("zellij", MULTIPLEXER, "Zellij"),
    ("screen", MULTIPLEXER, "GNU Screen"),
    ("starship", "starship", "Starship"),
    # Files and navigation
    ("ls eza exa lsd tree", FILES, "List"),
    ("yazi", FILES, "Yazi"),
    ("ranger", FILES, "ranger"),
    ("nnn", FILES, "nnn"),
    ("lf", FILES, "lf"),
    ("mc", FILES, "Midnight Commander"),
    ("vifm", FILES, "vifm"),
    ("broot", FILES, "broot"),
    ("zoxide z autojump", FILES, "zoxide"),
    ("cp mv rm mkdir ln chmod chown touch", FILES, "Files"),
    ("rsync", FILES, "rsync"),
    ("rclone", "rclone", "rclone"),
    ("syncthing", "syncthing", "Syncthing"),
    ("restic", ARCHIVE, "restic"),
    ("borg", "borgbackup", "BorgBackup"),
    # Reading and searching
    ("cat bat", PAGER, "cat"),
    ("less more most", PAGER, "Pager"),
    ("head tail", PAGER, "head and tail"),
    ("man tldr cheat", PAGER, "Manual"),
    ("glow mdcat", "markdown", "Glow"),
    ("grep egrep fgrep rg ag ack ugrep", SEARCH, "Search"),
    ("fd find locate mdfind", SEARCH, "Find"),
    ("fzf sk peco", SEARCH, "fzf"),
    ("jq gojq jaq", DATA, "jq"),
    ("yq", DATA, "yq"),
    ("fx gron jless", DATA, "JSON"),
    ("sed awk gawk cut sort uniq wc tr xargs column", TEXT, "Text"),
    ("vale", TEXT, "Vale"),
    # Monitoring and processes
    ("htop", MONITOR, "htop"),
    ("btop btm bottom", MONITOR, "btop"),
    ("top atop glances gtop gotop", MONITOR, "top"),
    ("nvtop", "nvidia", "nvtop"),
    ("iotop", DISK, "iotop"),
    ("ps procs pgrep pstree", PROCESS, "Processes"),
    ("kill pkill killall", PROCESS, "kill"),
    ("du dust ncdu gdu", DISK, "Disk usage"),
    ("df duf", DISK, "Disk free"),
    ("diskutil", DISK, "Disk Utility"),
    ("watch", WATCH, "watch"),
    ("entr watchexec watchman", WATCH, "File watcher"),
    ("tail-f lnav", LOGS, "Logs"),
    ("journalctl", LOGS, "journalctl"),
    ("neofetch fastfetch", SYSTEM, "System info"),
    ("uname sw_vers system_profiler", SYSTEM, "System"),
    ("caffeinate", "@cup.and.saucer", "caffeinate"),
    ("sleep", TIME, "sleep"),
    ("cron crontab at", TIME, "cron"),
    ("hyperfine", TIME, "hyperfine"),
    ("time", TIME, "time"),
    # Networking
    ("ssh", REMOTE, "SSH"),
    ("mosh", REMOTE, "Mosh"),
    ("et", REMOTE, "Eternal Terminal"),
    ("scp sftp", REMOTE, "Secure copy"),
    ("curl", "curl", "curl"),
    ("wget", "gnu", "Wget"),
    ("http https httpie", "httpie", "HTTPie"),
    ("xh", WEB, "xh"),
    ("aria2c", DOWNLOAD, "aria2"),
    ("yt-dlp youtube-dl", "youtube", "yt-dlp"),
    ("ping traceroute mtr", NETWORK, "Ping"),
    ("dig nslookup host whois", NETWORK, "DNS"),
    ("nc netcat socat telnet", NETWORK, "netcat"),
    ("nmap", NETWORK, "Nmap"),
    ("tcpdump tshark", "wireshark", "tcpdump"),
    ("bandwhich nethogs iftop", NETWORK, "Bandwidth"),
    ("tailscale tailscaled", "tailscale", "Tailscale"),
    ("wg wg-quick", "wireguard", "WireGuard"),
    ("cloudflared", "cloudflare", "cloudflared"),
    ("ngrok", "ngrok", "ngrok"),
    ("nginx", "nginx", "NGINX"),
    ("caddy", "caddy", "Caddy"),
    ("traefik", "traefikproxy", "Traefik"),
    ("haproxy", "haproxy", "HAProxy"),
    ("envoy", "envoyproxy", "Envoy"),
    ("openssl", "openssl", "OpenSSL"),
    ("certbot", "letsencrypt", "Certbot"),
    ("grpcurl", "@arrow.left.arrow.right", "gRPCurl"),
    ("websocat wscat", WEB, "WebSocket"),
    # Archives and media
    ("tar gzip gunzip xz zstd bzip2", ARCHIVE, "Archive"),
    ("zip unzip", ARCHIVE, "Zip"),
    ("7z 7zz unrar", ARCHIVE, "7-Zip"),
    ("ffmpeg ffprobe ffplay", "ffmpeg", "FFmpeg"),
    ("mpv", "mpv", "mpv"),
    ("vlc", "vlcmediaplayer", "VLC"),
    ("sox", MEDIA, "SoX"),
    ("magick convert mogrify identify", IMAGE, "ImageMagick"),
    ("exiftool", IMAGE, "ExifTool"),
    ("sips", IMAGE, "sips"),
    ("pandoc", PAGER, "Pandoc"),
    ("typst", "typst", "Typst"),
    ("pdflatex xelatex lualatex latexmk tectonic", "latex", "LaTeX"),
    ("gs ghostscript", PAGER, "Ghostscript"),
    ("dot neato", "@point.3.connected.trianglepath.dotted", "Graphviz"),
    ("mmdc", "mermaid", "Mermaid"),
    ("plantuml", "@square.on.square", "PlantUML"),
    ("d2", "@square.on.square", "D2"),
    # Security
    ("gpg gpg2", SECURITY, "GnuPG"),
    ("age", SECURITY, "age"),
    ("sops", SECURITY, "SOPS"),
    ("pass", SECURITY, "pass"),
    ("op", "1password", "1Password CLI"),
    ("bw", "bitwarden", "Bitwarden CLI"),
    ("ssh-keygen ssh-add", "@key", "SSH keys"),
    ("trivy", "trivy", "Trivy"),
    ("snyk", "snyk", "Snyk"),
    ("semgrep", SECURITY, "Semgrep"),
    ("vault", "vault", "Vault"),
    # Languages and runtimes
    ("python python3 ipython ptpython", "python", "Python"),
    ("pip pip3", "pypi", "pip"),
    ("pipx", "pypi", "pipx"),
    ("uv uvx", "uv", "uv"),
    ("poetry", "poetry", "Poetry"),
    ("pdm", "pdm", "PDM"),
    ("hatch", "python", "Hatch"),
    ("pyenv", "python", "pyenv"),
    ("conda mamba micromamba", "anaconda", "Conda"),
    ("pytest", "pytest", "pytest"),
    ("ruff", "ruff", "Ruff"),
    ("black", "python", "Black"),
    ("mypy", "python", "mypy"),
    ("jupyter jupyter-lab jupyter-notebook", "jupyter", "Jupyter"),
    ("django-admin", "django", "Django"),
    ("flask", "flask", "Flask"),
    ("uvicorn fastapi", "fastapi", "FastAPI"),
    ("node nodejs", "nodedotjs", "Node.js"),
    ("npm npx", "npm", "npm"),
    ("pnpm pnpx", "pnpm", "pnpm"),
    ("yarn", "yarn", "Yarn"),
    ("bun bunx", "bun", "Bun"),
    ("deno", "deno", "Deno"),
    ("nvm fnm volta n", "nodedotjs", "Node version manager"),
    ("tsc tsx ts-node", "typescript", "TypeScript"),
    ("vite", "vite", "Vite"),
    ("webpack", "webpack", "webpack"),
    ("esbuild", "esbuild", "esbuild"),
    ("rollup", "rollupdotjs", "Rollup"),
    ("parcel", PACKAGE, "Parcel"),
    ("turbo", "turborepo", "Turborepo"),
    ("nx", "nx", "Nx"),
    ("lerna", "lerna", "Lerna"),
    ("eslint", "eslint", "ESLint"),
    ("prettier", "prettier", "Prettier"),
    ("biome", "biome", "Biome"),
    ("oxlint", "@checkmark.seal", "Oxlint"),
    ("jest", "jest", "Jest"),
    ("vitest", "vitest", "Vitest"),
    ("playwright", "@theatermasks", "Playwright"),
    ("cypress", "cypress", "Cypress"),
    ("storybook", "storybook", "Storybook"),
    ("next", "nextdotjs", "Next.js"),
    ("nuxt nuxi", "nuxt", "Nuxt"),
    ("astro", "astro", "Astro"),
    ("svelte-kit sv", "svelte", "Svelte"),
    ("ng", "angular", "Angular CLI"),
    ("vue", "vuedotjs", "Vue CLI"),
    ("remix", "remix", "Remix"),
    ("expo eas", "expo", "Expo"),
    ("react-native", "react", "React Native"),
    ("electron", "electron", "Electron"),
    ("tauri cargo-tauri", "tauri", "Tauri"),
    ("ionic", "ionic", "Ionic"),
    ("cap", "capacitor", "Capacitor"),
    ("go gofmt", "go", "Go"),
    ("gopls", "go", "gopls"),
    ("air", "go", "Air"),
    ("goreleaser", "go", "GoReleaser"),
    ("cargo rustc rustup rust-analyzer", "rust", "Rust"),
    ("bacon", "rust", "bacon"),
    ("ruby irb", "ruby", "Ruby"),
    ("gem bundle bundler", "rubygems", "RubyGems"),
    ("rails", "rubyonrails", "Rails"),
    ("rake", "ruby", "Rake"),
    ("php", "php", "PHP"),
    ("composer", "composer", "Composer"),
    ("artisan", "laravel", "Laravel"),
    ("perl cpan", "perl", "Perl"),
    ("lua luajit", "lua", "Lua"),
    ("R Rscript", "r", "R"),
    ("julia", "julia", "Julia"),
    ("ghc ghci cabal stack", "haskell", "Haskell"),
    ("ocaml opam dune utop", "ocaml", "OCaml"),
    ("elixir iex mix", "elixir", "Elixir"),
    ("erl rebar3", "erlang", "Erlang"),
    ("gleam", "gleam", "Gleam"),
    ("zig", "zig", "Zig"),
    ("nim nimble", "nim", "Nim"),
    ("crystal shards", "crystal", "Crystal"),
    ("v", "v", "V"),
    ("dart", "dart", "Dart"),
    ("flutter fvm", "flutter", "Flutter"),
    ("java javac jshell", "openjdk", "Java"),
    ("kotlin kotlinc", "kotlin", "Kotlin"),
    ("scala sbt scala-cli", "scala", "Scala"),
    ("clojure clj lein", "clojure", "Clojure"),
    ("groovy", "apachegroovy", "Groovy"),
    ("gradle gradlew", "gradle", "Gradle"),
    ("mvn mvnw", "apachemaven", "Maven"),
    ("ant", "apacheant", "Ant"),
    ("dotnet", "dotnet", ".NET"),
    ("nuget", "nuget", "NuGet"),
    ("swift swiftc", "swift", "Swift"),
    ("xcodebuild xcrun xcode-select simctl", "xcode", "Xcode"),
    ("pod", "cocoapods", "CocoaPods"),
    ("fastlane", "fastlane", "fastlane"),
    ("adb", "android", "adb"),
    ("emulator sdkmanager avdmanager", "androidstudio", "Android SDK"),
    ("gcc g++ cc c++", "gnu", "GCC"),
    ("clang clang++ clangd", "llvm", "Clang"),
    ("make gmake", "gnu", "Make"),
    ("cmake ctest", "cmake", "CMake"),
    ("ninja", BUILD, "Ninja"),
    ("meson", BUILD, "Meson"),
    ("bazel bazelisk", "bazel", "Bazel"),
    ("buck buck2", BUILD, "Buck"),
    ("just", BUILD, "just"),
    ("task", "task", "Task"),
    ("earthly", BUILD, "Earthly"),
    ("dagger", BUILD, "Dagger"),
    ("gdb", "gnu", "GDB"),
    ("lldb", "llvm", "LLDB"),
    ("valgrind", DEBUG, "Valgrind"),
    ("strace ltrace dtrace dtruss", DEBUG, "Tracer"),
    ("perf", DEBUG, "perf"),
    ("wasmtime wasmer", "webassembly", "WebAssembly"),
    # Package managers and environments
    ("brew", "homebrew", "Homebrew"),
    ("port", "macports", "MacPorts"),
    ("mas", "appstore", "mas"),
    ("nix nix-shell nix-build nix-env nixos-rebuild home-manager", "nixos", "Nix"),
    ("apt apt-get dpkg", "debian", "APT"),
    ("dnf yum rpm", "fedora", "DNF"),
    ("pacman yay paru", "archlinux", "pacman"),
    ("apk", "alpinelinux", "apk"),
    ("snap", "snapcraft", "Snap"),
    ("flatpak", "flatpak", "Flatpak"),
    ("choco", "chocolatey", "Chocolatey"),
    ("asdf", PACKAGE, "asdf"),
    ("mise", PACKAGE, "mise"),
    ("direnv", "@folder.badge.gearshape", "direnv"),
    ("pkgx", PACKAGE, "pkgx"),
    ("devbox", PACKAGE, "Devbox"),
    # Containers and orchestration
    ("docker docker-compose", "docker", "Docker"),
    ("podman podman-compose", "podman", "Podman"),
    ("lazydocker ctop dive", "docker", "Docker TUI"),
    ("colima lima limactl", "docker", "Colima"),
    ("orb orbctl", "@circle.hexagongrid", "OrbStack"),
    ("container", "apple", "Apple container"),
    ("kubectl kubectx kubens kubecolor", "kubernetes", "kubectl"),
    ("k9s", "kubernetes", "k9s"),
    ("helm", "helm", "Helm"),
    ("kind minikube k3d k3s", "kubernetes", "Local Kubernetes"),
    ("kustomize", "kubernetes", "Kustomize"),
    ("argocd", "argo", "Argo CD"),
    ("flux", "flux", "Flux"),
    ("istioctl", "istio", "Istio"),
    ("linkerd", "linkerd", "Linkerd"),
    ("skaffold tilt", "kubernetes", "Kubernetes dev"),
    ("vagrant", "vagrant", "Vagrant"),
    ("qemu-system-x86_64 qemu-system-aarch64 qemu-img", "qemu", "QEMU"),
    ("VBoxManage", "virtualbox", "VirtualBox"),
    ("multipass", "ubuntu", "Multipass"),
    ("tart", "@desktopcomputer", "Tart"),
    # Infrastructure and cloud
    ("terraform", "terraform", "Terraform"),
    ("tofu", "opentofu", "OpenTofu"),
    ("terragrunt", "terraform", "Terragrunt"),
    ("pulumi", "pulumi", "Pulumi"),
    ("ansible ansible-playbook ansible-galaxy", "ansible", "Ansible"),
    ("packer", "packer", "Packer"),
    ("consul", "consul", "Consul"),
    ("nomad", "nomad", "Nomad"),
    ("waypoint", "hashicorp", "Waypoint"),
    ("boundary", "hashicorp", "Boundary"),
    ("aws sam cdk", "@cloud", "AWS CLI"),
    ("gcloud gsutil bq", "googlecloud", "Google Cloud CLI"),
    ("az", "@cloud", "Azure CLI"),
    ("doctl", "digitalocean", "DigitalOcean CLI"),
    ("fly flyctl", "flydotio", "Fly.io"),
    ("heroku", "@cloud", "Heroku CLI"),
    ("vercel vc", "vercel", "Vercel CLI"),
    ("netlify ntl", "netlify", "Netlify CLI"),
    ("wrangler", "cloudflareworkers", "Wrangler"),
    ("railway", "railway", "Railway CLI"),
    ("render", "render", "Render CLI"),
    ("supabase", "supabase", "Supabase CLI"),
    ("firebase", "firebase", "Firebase CLI"),
    ("hcloud", "hetzner", "Hetzner Cloud CLI"),
    ("linode-cli", "akamai", "Linode CLI"),
    ("oci", "@cloud", "OCI CLI"),
    ("ibmcloud", "@cloud", "IBM Cloud CLI"),
    ("serverless sls", "serverless", "Serverless"),
    ("sst", "sst", "SST"),
    ("modal", "modal", "Modal"),
    ("coder", "coder", "Coder"),
    ("daytona", "@cloud", "Daytona"),
    ("gitpod", "gitpod", "Gitpod"),
    ("devpod", "@cloud", "DevPod"),
    ("stripe", "stripe", "Stripe CLI"),
    ("sentry-cli", "sentry", "Sentry CLI"),
    ("datadog-agent", "datadog", "Datadog"),
    ("grafana grafana-server", "grafana", "Grafana"),
    ("prometheus promtool", "prometheus", "Prometheus"),
    ("shopify", "shopify", "Shopify CLI"),
    ("twilio", "@phone", "Twilio CLI"),
    ("netlify-cms", "netlify", "Netlify"),
    ("minio mc-minio", "minio", "MinIO"),
    ("ceph", "ceph", "Ceph"),
    # CI
    ("act", "githubactions", "act"),
    ("circleci", "circleci", "CircleCI CLI"),
    ("buildkite-agent bk", "buildkite", "Buildkite"),
    ("jenkins", "jenkins", "Jenkins"),
    ("gitlab-runner", "gitlab", "GitLab Runner"),
    # Databases
    ("psql pg_dump pg_restore pgcli postgres", "postgresql", "PostgreSQL"),
    ("mysql mysqldump mycli", "mysql", "MySQL"),
    ("mariadb", "mariadb", "MariaDB"),
    ("sqlite3 litecli", "sqlite", "SQLite"),
    ("mongosh mongo mongod", "mongodb", "MongoDB"),
    ("redis-cli redis-server iredis", "redis", "Redis"),
    ("valkey-cli valkey-server", "redis", "Valkey"),
    ("duckdb", "duckdb", "DuckDB"),
    ("clickhouse clickhouse-client", "clickhouse", "ClickHouse"),
    ("cqlsh", "apachecassandra", "Cassandra"),
    ("cockroach", "cockroachlabs", "CockroachDB"),
    ("pscale", "planetscale", "PlanetScale CLI"),
    ("neonctl", "@cylinder.split.1x2", "Neon CLI"),
    ("turso", "turso", "Turso CLI"),
    ("influx", "influxdb", "InfluxDB"),
    ("cypher-shell", "neo4j", "Neo4j"),
    ("etcd etcdctl", "etcd", "etcd"),
    ("kafka-topics kafka-console-consumer kcat", "apachekafka", "Kafka"),
    ("rabbitmqctl", "rabbitmq", "RabbitMQ"),
    ("nats nats-server", "natsdotio", "NATS"),
    ("prisma", "prisma", "Prisma"),
    ("drizzle-kit", "drizzle", "Drizzle"),
    ("dbt", DATABASE, "dbt"),
    ("snowsql snow", "snowflake", "Snowflake CLI"),
    ("databricks", "databricks", "Databricks CLI"),
    ("spark-shell pyspark spark-submit", "apachespark", "Spark"),
    ("airflow", "apacheairflow", "Airflow"),
    ("usql harlequin", DATABASE, "SQL client"),
    # AI tools beyond the shipped agents
    ("ollama", "ollama", "Ollama"),
    ("llama-cli llama-server", AI, "llama.cpp"),
    ("llm", AI, "LLM"),
    ("aider", AI, "Aider"),
    ("gemini", "googlegemini", "Gemini CLI"),
    ("goose", AI, "Goose"),
    ("sgpt mods aichat", AI, "Chat CLI"),
    ("huggingface-cli hf", "huggingface", "Hugging Face CLI"),
    ("mistral vibe", "mistralai", "Mistral"),
    ("perplexity", "perplexity", "Perplexity"),
    ("plandex", AI, "Plandex"),
    ("continue cn", AI, "Continue"),
    ("q", AI, "Amazon Q"),
    ("kiro kiro-cli", AI, "Kiro"),
    ("junie", "jetbrains", "Junie"),
    ("devin", AI, "Devin"),
    ("warp", "warp", "Warp"),
    # macOS
    ("open", "apple", "open"),
    ("pbcopy pbpaste", CLIPBOARD, "Clipboard"),
    ("defaults launchctl plutil", "apple", "macOS"),
    ("softwareupdate", "apple", "Software Update"),
    ("say", "@speaker.wave.2", "say"),
    ("osascript", "apple", "AppleScript"),
    ("codesign notarytool spctl", SECURITY, "Code signing"),
    ("security", SECURITY, "Keychain"),
    ("networksetup scutil", NETWORK, "Network setup"),
    ("pmset", "@battery.75", "pmset"),
    ("hdiutil", DISK, "hdiutil"),
    # Productivity
    ("todoist", "todoist", "Todoist"),
    ("task-warrior tw", "@checklist", "Taskwarrior"),
    ("obsidian", "obsidian", "Obsidian"),
    ("notion ntn", "notion", "Notion"),
    ("slack", "@bubble.left.and.bubble.right", "Slack"),
    ("discord", "discord", "Discord"),
    ("linear", "linear", "Linear"),
    ("jira", "jira", "Jira CLI"),
    ("spotify spotify_player spt", "spotify", "Spotify"),
    ("calcurse", "@calendar", "calcurse"),
    ("bc qalc calc", "@function", "Calculator"),
    ("weechat irssi", "@bubble.left.and.bubble.right", "IRC"),
    ("newsboat", "@newspaper", "newsboat"),
    ("w3m lynx", WEB, "Text browser"),
    ("ladybird", WEB, "Ladybird"),
    ("vhs", MEDIA, "VHS"),
    ("asciinema", "asciinema", "asciinema"),
    ("gum", "@sparkles.rectangle.stack", "Gum"),
    ("cowsay fortune sl lolcat cmatrix", "@face.smiling", "Toy"),
]


def luminance(hex_colour: str) -> float:
    r, g, b = (int(hex_colour[i:i + 2], 16) / 255 for i in (0, 2, 4))
    return 0.2126 * r + 0.7152 * g + 0.0722 * b


def main() -> None:
    package = Path(sys.argv[1])
    brands = {entry["slug"]: entry
              for entry in json.loads((package / "data/simple-icons.json").read_text())}
    tools, missing, seen = [], [], {}
    for commands, source, title in TOOLS:
        names = commands.split()
        for name in names:
            if name in seen:
                sys.exit(f"command {name!r} listed twice: {seen[name]} and {names[0]}")
            seen[name] = names[0]
        tool = {"id": names[0], "title": title, "commands": names}
        if source.startswith("@"):
            tool["symbol"] = source[1:]
        elif source not in brands:
            missing.append(f"{names[0]} → {source}")
            continue
        else:
            svg = (package / "icons" / f"{source}.svg").read_text()
            paths = re.findall(r'<path d="([^"]+)"', svg)
            if len(paths) != 1:
                sys.exit(f"{source}.svg has {len(paths)} paths")
            hex_colour = brands[source]["hex"]
            tool["brand"] = source
            tool["path"] = paths[0]
            tool["plate"] = hex_colour
            # Dark ink on a light plate, white on anything else.
            tool["ink"] = "000000" if luminance(hex_colour) > 0.72 else "FFFFFF"
        tools.append(tool)
    if missing:
        sys.exit("slugs not in Simple Icons:\n  " + "\n  ".join(missing))
    out = Path(__file__).resolve().parent.parent / "Sources/termio/Resources/command-icons.json"
    out.write_text(json.dumps({"source": "Simple Icons (CC0-1.0), simpleicons.org",
                               "tools": tools}, separators=(",", ":")) + "\n")
    branded = sum("brand" in t for t in tools)
    print(f"{len(tools)} tools, {len(seen)} commands, {branded} brand marks → {out}")


if __name__ == "__main__":
    main()
