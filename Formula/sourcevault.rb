class Sourcevault < Formula
  desc "Private, local code memory for AI - cited semantic code search"
  # The source repo is private; this tap hosts the release tarballs.
  homepage "https://github.com/sourcevault-ai/homebrew-tap"
  url "https://github.com/sourcevault-ai/homebrew-tap/releases/download/v1.75.0/sourcevault-v1.75.0.tar.gz"
  # From the release asset's .tar.gz.sha256 sidecar (published by the
  # private source repo's release workflow).
  sha256 "1f7805ac71ef01b58e9426053dbfe9498a2eb73e3fd01697d3ba20af68631fc7"
  license :cannot_represent

  depends_on "node@24"
  depends_on "ollama"
  # No vector database since v1.49: code vectors and git history live in a
  # SQLite file under the state dir. `sourcevault-ai/tap/chromadb` remains in
  # this tap for installs that indexed on ChromaDB before v1.49 (their
  # settings pin it until they run `npm run migrate-vectors -- --to sqlite`),
  # but it is no longer a dependency of a fresh install.

  def install
    # Release tarballs ship dashboard/dist prebuilt; production deps only.
    # (The build sandbox allows network, so transitive postinstall downloads
    # like onnxruntime's native binary work here.)
    system "npm", "ci", "--omit=dev", "--no-fund", "--no-audit"
    libexec.install Dir["*"]

    # node@24 is keg-only (not on PATH) — reference its binary explicitly.
    # The env file is sourced login-shell-style, mirroring the launchd
    # template this replaces; state/repo dirs default under Homebrew's var.
    (bin/"sourcevault").write <<~EOS
      #!/bin/bash
      # SOURCEVAULT_ENV_FILE overrides the config location (e.g. /dev/null
      # to run purely from the process environment).
      ENV_FILE="${SOURCEVAULT_ENV_FILE:-#{etc}/sourcevault/sourcevault.env}"
      if [ -f "$ENV_FILE" ]; then
        set -a
        . "$ENV_FILE"
        set +a
      fi
      # Tell the app which env file was loaded (token rotation rewrites it).
      export SOURCEVAULT_ENV_FILE="$ENV_FILE"
      export SOURCEVAULT_STATE_DIR="${SOURCEVAULT_STATE_DIR:-#{var}/sourcevault/state}"
      export REPO_ROOT="${REPO_ROOT:-#{var}/sourcevault/repos}"
      exec "#{formula_opt_bin("node@24")}/node" "#{libexec}/bin/sourcevault.js" "$@"
    EOS

    # Writes the config and its secrets on a fresh install; a no-op when the
    # file exists, so upgrades and reinstalls never overwrite it. It is a
    # script because `post_install_steps` is declarative and runs no Ruby.
    (libexec/"brew-init-env").write <<~EOS
      #!/bin/bash
      set -euo pipefail
      umask 077
      ENV_DIR="#{etc}/sourcevault"
      ENV_FILE="$ENV_DIR/sourcevault.env"
      [ -e "$ENV_FILE" ] && exit 0
      secret() { od -An -tx1 -N32 /dev/urandom | tr -d ' \\n'; }
      mkdir -p "$ENV_DIR"
      cat > "$ENV_FILE.tmp" <<ENV
      # SourceVault configuration — sourced by the sourcevault launcher.
      # Secrets were generated at install time; rotate the dashboard token
      # from Settings -> Security in the dashboard.
      HOST=127.0.0.1
      PORT=9000
      AGENT_NAME=sourcevault

      REPO_ROOT=#{var}/sourcevault/repos
      SOURCEVAULT_STATE_DIR=#{var}/sourcevault/state

      # Only used by installs whose stores are pinned to ChromaDB (indexed
      # before v1.49). Fresh installs keep vectors in a local SQLite file.
      CHROMA_URL=http://127.0.0.1:8000
      CHROMA_COLLECTION=codebase

      OLLAMA_HOST=http://127.0.0.1:11434
      OLLAMA_EMBED_MODEL=nomic-embed-text

      # Unlicensed installs run a 7-day trial capped at one indexed
      # repository. A license key (Settings -> License in the dashboard)
      # continues past the trial and raises or removes the cap.
      SOURCEVAULT_DEFAULT_MAX_REPOS=1

      CODE_SEARCH_HMAC_SECRET=$(secret)
      DASHBOARD_TOKEN=$(secret)
      ENV
      mv "$ENV_FILE.tmp" "$ENV_FILE"
    EOS
    (libexec/"brew-init-env").chmod 0755
  end

  post_install_steps do
    mkdir_p "sourcevault/state", base: :var
    mkdir_p "sourcevault/repos", base: :var

    # Upgrades delete the old keg while a running service keeps executing
    # from it (every file lookup ENOENTs until a manual restart). Kick the
    # service so it comes back on the keg just installed. kickstart -k fails
    # quietly when the service isn't loaded.
    # Homebrew 6 labels services `sh.brew.<name>`; older Homebrew used
    # `homebrew.mxcl.<name>`. Kick whichever is loaded, or the upgrade leaves
    # the previous version serving from a keg that no longer exists.
    on_macos do
      run "/bin/sh", args: ["-c", <<~SH], print_stderr: false
        for label in sh.brew.sourcevault homebrew.mxcl.sourcevault; do
          /bin/launchctl kickstart -k "gui/$(id -u)/$label" 2>/dev/null
        done
        true
      SH
    end

    # Generate config + secrets once; never overwritten on upgrade/reinstall.
    unless_path_exists "sourcevault/sourcevault.env", base: :etc do
      run "brew-init-env", base: :libexec, writable_paths: ["sourcevault"], writable_base: :etc
    end
  end

  service do
    run [opt_bin/"sourcevault"]
    keep_alive true
    working_dir var/"sourcevault"
    log_path var/"log/sourcevault.log"
    error_log_path var/"log/sourcevault.err.log"
  end

  def caveats
    <<~EOS
      One command finishes the install: it starts the service (which starts
      Ollama), pulls the embedding model and the reasoning model for this
      machine's RAM (qwen3.5:9b on 16 GB+, qwen3.5:4b on 8-12 GB), checks
      everything, and opens the dashboard already signed in:
        sourcevault setup

      Until the models arrive the dashboard runs lite (keyword and symbol
      search, file reads, MCP) and switches to the full stack by itself.
      Later: `sourcevault open` opens the dashboard signed in without showing
      the token; `sourcevault doctor` checks the install.

      Configuration (secrets generated at install):
        #{etc}/sourcevault/sourcevault.env
      The token itself, for another machine or an API client:
        grep DASHBOARD_TOKEN #{etc}/sourcevault/sourcevault.env

      Upgrading from 1.48 or earlier? Your indexes were built on ChromaDB and
      stay pinned to it, so keep `brew services start sourcevault-ai/tap/chromadb`
      running (and do not `brew autoremove` it) until you run
      `npm run migrate-vectors -- --to sqlite` in #{opt_libexec} and switch
      the stores under Settings -> Advanced.

      Put the dashboard in your Dock:
        sourcevault app
      (or in a browser Chrome/Edge offer "Install app" and Safari has
      File -> Add to Dock)

      Index a repo from the dashboard, or from the terminal:
        cd #{opt_libexec} && npm run code-repos -- add <git-url>
        cd #{opt_libexec} && npm run index-codebase -- <repo-name>

      Includes a 7-day trial with one indexed repository. Enter a license
      key (Settings -> Plan & licence) to continue past the trial and add more
      repositories: https://sourcevault.ai
    EOS
  end

  test do
    # The server needs Ollama to be useful, but it must at least boot
    # and answer the liveness probe with nothing else running.
    port = free_port
    env = { "PORT" => port.to_s, "HOST" => "127.0.0.1", "SOURCEVAULT_SKIP_STARTUP_PROBE" => "1",
            "SOURCEVAULT_ENV_FILE" => "/dev/null",
            "SOURCEVAULT_STATE_DIR" => (testpath/"state").to_s, "REPO_ROOT" => (testpath/"repos").to_s }
    pid = spawn(env, bin/"sourcevault")
    sleep 5
    output = shell_output("curl -s http://127.0.0.1:#{port}/health")
    assert_match "ok", output
  ensure
    Process.kill("TERM", pid)
  end
end
