{
  pkgs,
  lib,
  source,
  piPackage,
  nativeSessionLock,
  matrixBridge,
  bridgePiWrapper,
  bridgeLocalOnlyWrapper,
  bridgeModuleReport,
  piHarnessPackage,
  piHarnessResources,
  piRPackage,
  agentgraphPiResources,
  lspDisabledPiWrapper,
  mattPocockSkillsResources,
  migrateTkApp,
  playwrightAgentCli,
  piLspExtension,
  typeSetup,
  lspPackages,
}:
let
  # Every deterministic component is bounded, including leaked test handles,
  # Python fixtures, schema validation and source/package checks. Dependency
  # builds are separate; this deadline begins when the check itself starts.
  boundedCheck = name: attrs: script: pkgs.runCommand name attrs ''
    echo "verification: ${name} started (180s deadline)"
    if ${pkgs.coreutils}/bin/timeout --kill-after=5s 180s \
      ${pkgs.bash}/bin/bash -e -o pipefail ${pkgs.writeText "${name}-check.sh" script}; then
      echo "verification: ${name} passed"
    else
      result=$?
      echo "verification: ${name} failed (exit $result; 124 means deadline exceeded)" >&2
      exit "$result"
    fi
  '';
  nodeTest = "${pkgs.nodejs}/bin/node --test --test-timeout=60000";
  matrixMarkdown = pkgs.callPackage ./matrix-markdown.nix { };
  prepareSource = ''
    work="$TMPDIR/pi-harness-source"
    cp -R --no-preserve=mode ${source} "$work"
    chmod -R u+w "$work"
    cd "$work"
  '';

  sourceContracts = boundedCheck "pi-harness-source-contracts" {
    nativeBuildInputs = [ pkgs.coreutils pkgs.gnugrep pkgs.jq pkgs.nodejs ];
  } ''
    ${prepareSource}
    node scripts/verification/resource-contract.mjs .
    if grep -n -E 'from "node:(child_process|http|https)"|MATRIX_ACCESS_TOKEN|send-keys' \
      config/agent/extensions/matrix-bridge/adapter.ts; then
      echo "native adapter crossed the bridge authority seam" >&2
      exit 1
    fi
    if grep -R -n -F 'node:readline' eval/rpc; then
      echo "eval RPC engine must use strict LF framing, not Node readline" >&2
      exit 1
    fi
    test ! -e config/agent/extensions/remote-session
    test ! -e config/agent/extensions/managed-sessions
    test ! -e config/agent/skills/managed-host
    test ! -e config/agent/managed-host-policy.json
    test ! -e nix/managed-session-relay.nix
    test ! -e bin/pi-matrix-whoami
    touch "$out"
  '';

  schemaContracts = boundedCheck "pi-harness-schema-contracts" {
    nativeBuildInputs = [ pkgs.check-jsonschema pkgs.coreutils ];
  } ''
    ${prepareSource}
    reject() {
      local schema=$1
      shift
      if check-jsonschema --schemafile "$schema" "$@"; then
        echo "invalid fixture unexpectedly passed $schema: $*" >&2
        exit 1
      fi
    }
    (
      cd eval/contracts/schemas/v1
      fixture_root=../../fixtures
      check-jsonschema --check-metaschema ./*.schema.json
      check-jsonschema --schemafile pack.schema.json "$fixture_root/valid/pack.json"
      check-jsonschema --schemafile scenario.schema.json \
        "$fixture_root/valid/scenarios/sensor-smoke.json" "$fixture_root/valid/scenarios/ui-policy-v1.json"
      check-jsonschema --schemafile synthetic-provenance.schema.json "$fixture_root/valid/provenance.json"
      check-jsonschema --schemafile metrics.schema.json "$fixture_root/valid/metrics.json"
      check-jsonschema --schemafile run-result.schema.json "$fixture_root/valid/run-result.json"
      check-jsonschema --schemafile comparison.schema.json "$fixture_root/valid/baselines/reviewed-summary.json"
      for fixture in pack-traversal pack-absolute pack-external-uri pack-nul-path pack-trailing-slash; do
        reject pack.schema.json "$fixture_root/invalid/$fixture.json"
      done
      # These are schema-valid and are rejected by the semantic loader tests.
      check-jsonschema --schemafile pack.schema.json \
        "$fixture_root/invalid/pack-duplicate-suite-id.json" "$fixture_root/invalid/pack-unknown-scenario.json"
      for fixture in scenario-generator-missing-outputs scenario-missing-provenance scenario-not-synthetic; do
        reject scenario.schema.json "$fixture_root/invalid/$fixture.json"
      done
      for fixture in provenance-extra-property provenance-missing-synthetic provenance-not-synthetic; do
        reject synthetic-provenance.schema.json "$fixture_root/invalid/$fixture.json"
      done
      for fixture in assertion-file-missing-expected assertion-final-text-missing-condition assertion-git-missing-condition assertion-oracle-missing-target assertion-ui-missing-condition; do
        reject assertion.schema.json "$fixture_root/invalid/$fixture.json"
      done
    )
    (
      cd eval/contracts/schemas/v2
      fixture_root=../../fixtures
      check-jsonschema --check-metaschema ./*.schema.json
      check-jsonschema --schemafile scenario.schema.json \
        "$fixture_root/valid/scenarios/sensor-smoke-v2.json" "$fixture_root/invalid/scenario-duplicate-ui-dialog.json"
      reject scenario.schema.json "$fixture_root/invalid/scenario-unsupported-version.json"
      reject ui-policy.schema.json "$fixture_root/invalid/ui-policy-response-mismatch.json"
    )
    (
      cd eval/contracts/schemas/v3
      fixture_root=../../fixtures
      check-jsonschema --check-metaschema ./*.schema.json
      check-jsonschema --schemafile scenario.schema.json "$fixture_root/valid/scenarios/sensor-smoke-v3.json"
    )
    touch "$out"
  '';

  testBuild = boundedCheck "pi-harness-typescript-test-build" {
    nativeBuildInputs = [ pkgs.coreutils pkgs.typescript ];
  } ''
    ${prepareSource}
    ${typeSetup}
    mkdir -p "$out/build" "$out/source"
    tsc --project tsconfig.test.json --outDir "$out/build"
    cp ${nativeSessionLock}/lib/session-lock.cjs "$out/build/config/agent/extensions/matrix-bridge/session-lock.cjs"
    cp -R config eval tests bin scripts .aloop.json .pi-types "$out/source/"
  '';

  runCompiledTests = {
    name,
    selector,
    extraInputs ? [ ],
    environment ? "",
    nodeArgs ? "",
    commandPrefix ? "",
  }: boundedCheck name {
    nativeBuildInputs = [ pkgs.bash pkgs.coreutils pkgs.git pkgs.nodejs pkgs.jq pkgs.gnugrep ] ++ extraInputs;
  } ''
    export HOME="$TMPDIR/home"
    mkdir -p "$HOME"
    work="$TMPDIR/work"
    cp -R --no-preserve=mode ${testBuild}/source "$work"
    chmod -R u+w "$work"
    chmod +x "$work/bin/pi-playwright"
    cd "$work"
    export NODE_PATH=${matrixMarkdown}/lib/node_modules:${piPackage}/lib/node_modules/@earendil-works/pi-coding-agent/node_modules:${piPackage}/lib/node_modules/@mariozechner/pi-coding-agent/node_modules
    mapfile -t test_files < <(${selector})
    if [[ ''${#test_files[@]} -eq 0 ]]; then
      echo "${name}: no tests selected" >&2
      exit 1
    fi
    ${environment}
    # Bound leaked handles / unreachable async test barriers as well as tests
    # that declare their own deadlines. A timeout is a failure, never a pass.
    ${commandPrefix} ${nodeTest} ${nodeArgs} "''${test_files[@]}"
    touch "$out"
  '';

  unitTests = runCompiledTests {
    name = "pi-harness-unit-tests";
    nodeArgs = "--test-concurrency=4";
    # Nix sandbox input binds can have rw VFS flags despite immutable ownership.
    # Give the synthetic snapshot a real private read-only mount; never weaken
    # the production migrator's kernel check or skip it in the canonical gate.
    commandPrefix = ''${lib.getExe pkgs.bubblewrap} --bind / / --dev-bind /dev /dev --ro-bind "$PI_BRIDGE_MIGRATION_FIXTURE" "$PI_BRIDGE_MIGRATION_FIXTURE" --'';
    extraInputs = [ pkgs.python3 pkgs.tmux pkgs.direnv ];
    selector = ''
      find ${testBuild}/build/tests -maxdepth 1 -type f -name '*.test.js' \
        ! -name 'eval-*.test.js' \
        ! -name 'lsp-live.test.js' \
        ! -name 'bridge-chat-*.test.js' | sort
      find tests -maxdepth 1 -type f -name 'bridge-*.test.mjs' ! -name 'bridge-chat-*' | sort
    '';
    environment = ''
      export PI_HARNESS_JQ=${lib.getExe pkgs.jq}
      export PI_TEST_BASH=${lib.getExe pkgs.bash}
      export PI_NATIVE_LOCK_ADDON=${nativeSessionLock}/lib/session-lock.node
      export PI_BRIDGE_TEST_PI=${piPackage}/bin/pi
      export PI_BRIDGE_TEST_SDK=${piPackage}/lib/node_modules/@earendil-works/pi-coding-agent/dist
      export PI_BRIDGE_MIGRATION_FIXTURE=${source}/tests/fixtures/matrix-migration
      export PI_BRIDGE_MIGRATION_MAIN=${matrixBridge}/lib/matrix-bridge/migration-main.js
      export PI_BRIDGE_MIGRATION_BWRAP=${lib.getExe pkgs.bubblewrap}
      export PI_BRIDGE_TEST_STORE=${testBuild}/build/config/agent/extensions/matrix-bridge/store.js
      export PI_BRIDGE_TEST_MAIN=${matrixBridge}/lib/matrix-bridge/main.js
      export PI_TASK_TEST_HELPER=${matrixBridge}/bin/pi-task-workspace
      export PI_TASK_TEST_GIT=${lib.getExe pkgs.git}
      export PI_TASK_TEST_PYTHON=${lib.getExe pkgs.python3}
      export PI_TASK_TEST_GIT_WAITER=${matrixBridge}/lib/matrix-bridge/task-git.py
      export PI_TASK_TEST_DIRENV=${lib.getExe pkgs.direnv}
      export PI_TASK_TEST_ENV=${lib.getExe' pkgs.coreutils "env"}
      export PI_TASK_TEST_SESSION_MANAGER=${piPackage}/lib/node_modules/@earendil-works/pi-coding-agent/dist/core/session-manager.js
      export PI_TEST_TMUX=${pkgs.tmux}/bin/tmux
      export PI_TEST_PYTHON=${pkgs.python3}/bin/python3
      export PI_TEST_DIRENV=${lib.getExe pkgs.direnv}
    '';
  };

  piRIntegration = boundedCheck "pi-harness-pi-r-integration" {
    nativeBuildInputs = [ pkgs.git pkgs.nodejs ];
  } ''
    PI_HARNESS_NORMAL_PI=${piHarnessPackage}/bin/pi \
      PI_HARNESS_LOCAL_PI=${piHarnessPackage}/bin/pi-r-local \
      ${nodeTest} ${source}/tests/pi-r-integration.test.mjs ${source}/tests/experiment-defaults.test.mjs
    touch "$out"
  '';

  # Reuse the canonical TypeScript build. The standalone eval app keeps its
  # own package, but verification must not compile the same sources twice.
  evalTests = boundedCheck "pi-harness-eval-self-test-check" {
    nativeBuildInputs = [ pkgs.bash pkgs.coreutils pkgs.git pkgs.nodejs ] ++ lib.optionals pkgs.stdenv.hostPlatform.isLinux [ pkgs.bubblewrap ];
  } ''
    export HOME="$TMPDIR/home"
    mkdir -p "$HOME"
    work="$TMPDIR/work"
    cp -R --no-preserve=mode ${testBuild}/source "$work"
    chmod -R u+w "$work"
    cd "$work"
    # Eval files exercise process-global sandbox and Git environment state;
    # keep them serial while still reusing the shared TypeScript build.
    env -i \
      HOME="$HOME" \
      TMPDIR="$TMPDIR" \
      PATH="$PATH" \
      PI_TEST_SHELL=${lib.getExe pkgs.bash} \
      ${lib.optionalString pkgs.stdenv.hostPlatform.isLinux "PI_EVAL_BWRAP=${lib.getExe pkgs.bubblewrap} \\"}
      ${nodeTest} --test-concurrency=1 \
        ${testBuild}/build/tests/eval-*.test.js
    touch "$out"
  '';

  packageContracts = boundedCheck "pi-harness-package-contracts" {
    nativeBuildInputs = [ pkgs.check-jsonschema pkgs.coreutils pkgs.gnugrep pkgs.git pkgs.jq pkgs.nodejs ];
  } ''
    export HOME="$TMPDIR/home"
    mkdir -p "$HOME"
    agent_root=${piHarnessResources}/share/pi-harness/agent
    test -L ${piHarnessPackage}/share/pi-harness/agent
    for extension in ${lib.concatMapStringsSep " " lib.escapeShellArg piHarnessResources.piResources.extensions}; do
      test -f "$extension" || { echo "missing packaged extension: $extension" >&2; exit 1; }
    done
    test ! -e "$agent_root/extensions/managed-sessions"
    test ! -e "$agent_root/skills/managed-host"
    test ! -e "$agent_root/managed-host-policy.json"
    test -d "$agent_root/extensions/node_modules/typebox"
    test -f "$agent_root/migration-skills/migrate-tk-to-github/SKILL.md"
    test ! -e "$agent_root/skills/migrate-tk-to-github"
    test -f "$agent_root/skills/playwright-browser/SKILL.md"
    test ! -e "$agent_root/extensions/remote-session"

    test -f ${agentgraphPiResources}/share/agentgraph-pi/extensions/agentgraph/index.ts
    test -f ${agentgraphPiResources}/share/agentgraph-pi/skills/agentgraph-operator/SKILL.md
    test -e ${piHarnessPackage}/bin/ag
    test -e ${piHarnessPackage}/bin/agentgraph-postgres
    test -x ${piHarnessPackage}/bin/pi-playwright
    test -x ${piHarnessPackage}/bin/pi-r-local
    test ! -e ${piHarnessPackage}/bin/pi-matrix-whoami
    test ! -e ${piHarnessPackage}/bin/pi-managed-session-relay
    test ! -e ${piHarnessPackage}/bin/pi-managed-session
    test -x ${matrixBridge}/bin/pi-bridge-migrate
    test ! -e ${matrixBridge}/lib/managed-sessions
    test -x ${matrixBridge}/bin/pi-matrix-bridge
    test -x ${piHarnessPackage}/bin/pi-session
    test ! -e ${piHarnessPackage}/bin/tk
    test -x ${migrateTkApp}/bin/pi-migrate-tk

    launcher_identity=${piHarnessPackage}/share/pi-harness/eval/launcher-identity.json
    check-jsonschema --check-metaschema ${source}/eval/launcher/schemas/v1/launcher-identity.schema.json ${source}/eval/launcher/schemas/v1/runtime-provenance.schema.json
    check-jsonschema --schemafile ${source}/eval/launcher/schemas/v1/launcher-identity.schema.json "$launcher_identity"
    jq -e '
      .schemaVersion == "1.0.0"
      and .launcher.id == "pi-r-local"
      and .launcher.path == "${piHarnessPackage}/bin/pi-r-local"
      and .launcher.defaultArgs == ["--mode", "rpc", "--no-session"]
      and .launcher.requiredResourceBindings == [
        "${piRPackage.resourcePaths.root}",
        "${piRPackage.resourcePaths.extension}",
        "${piRPackage.resourcePaths.skill}"
      ]
      and .piR.resourceRoot == "${piRPackage.resourcePaths.root}"
      and .piR.extensionPath == "${piRPackage.resourcePaths.extension}"
      and .piR.skillPath == "${piRPackage.resourcePaths.skill}"
    ' "$launcher_identity" >/dev/null

    launcher_attestation=$(mktemp)
    trap 'rm -f "$launcher_attestation"' EXIT
    PI_EVAL_ATTESTATION_PATH="$launcher_attestation" ${piHarnessPackage}/bin/pi-r-local --version >/dev/null
    jq -e '
      .launcherId == "pi-r-local"
      and .resourceRoot == "${piRPackage.resourcePaths.root}"
      and .extensionPath == "${piRPackage.resourcePaths.extension}"
      and .skillPath == "${piRPackage.resourcePaths.skill}"
    ' "$launcher_attestation" >/dev/null

    for resource in \
      ${piRPackage.resourcePaths.extension} ${piRPackage.resourcePaths.scoutExtension} \
      ${piRPackage.resourcePaths.skill} ${piRPackage.resourcePaths.reference} \
      ${piRPackage.resourcePaths.formatter} ${piRPackage.resourcePaths.parserQuery} \
      ${piRPackage.resourcePaths.nixpkgsPin} ${piRPackage.resourcePaths.dataInspector} \
      ${piRPackage.resourcePaths.valueSummary}; do
      test -f "$resource" || { echo "missing pi-r resource: $resource" >&2; exit 1; }
    done
    for executable in ${piRPackage.resourcePaths.cli} ${piRPackage.resourcePaths.rscript} ${piRPackage.resourcePaths.parser} ${piRPackage.resourcePaths.sandbox}; do
      test -x "$executable" || { echo "missing pi-r executable: $executable" >&2; exit 1; }
    done
    ${playwrightAgentCli}/bin/playwright-cli-fallback --version | grep -Fx '0.1.17' >/dev/null

    PI_HARNESS_NORMAL_PI=${piHarnessPackage}/bin/pi \
      PI_HARNESS_LOCAL_PI=${piHarnessPackage}/bin/pi-r-local \
      PI_HARNESS_NATIVE_PI=${bridgePiWrapper}/bin/pi \
      PI_HARNESS_NATIVE_LOCAL_ONLY_PI=${bridgeLocalOnlyWrapper}/bin/pi-local-only \
      PI_HARNESS_WORKER_EXTENSION=${piHarnessResources}/share/pi-harness/agent/extensions/worker-runner/index.ts \
      ${nodeTest} ${source}/tests/engineering-runtime.test.mjs
    PI_HARNESS_HEADLESS_PI=${piHarnessPackage}/bin/pi-aloop \
      ${nodeTest} ${source}/tests/aloop-headless.test.mjs

    # High-value negative package assertions remain explicit security contracts.
    ! grep -F 'extensions/remote-session/' ${piHarnessPackage}/bin/pi
    ! grep -F 'managed-sessions/adapter/' ${piHarnessPackage}/bin/pi
    ! grep -F 'native-test.env' ${bridgePiWrapper}/bin/pi
    touch "$out"
  '';

  moduleContracts = boundedCheck "pi-harness-module-contracts" {
    nativeBuildInputs = [ pkgs.coreutils pkgs.gnugrep pkgs.jq pkgs.python3 ];
  } ''
    ${prepareSource}
    python3 -m unittest discover -s tests -p test_runtime_pin.py -v
    jq -e '(.assertions | all) and .userLingers and .disabledHasNoBridge and .legacyOptionAbsent and .legacyOptionRejected
      and .services == ["pi-matrix-bridge"]
      and .service.wantedBy == ["default.target"]
      and .service.after == ["network-online.target"]
      and .service.unitConfig.ConditionUser == "operator"
      and (.service | has("partOf") or has("bindsTo") or has("requires") or has("preStop") or has("postStop") | not)
      and .service.serviceConfig.LoadCredential == ["matrix-token:/run/secrets/native-test.env"]
      and (.service.serviceConfig | has("EnvironmentFile") | not)
      and .service.serviceConfig.KillMode == "process"
      and .service.serviceConfig.NoNewPrivileges == false
      and .service.serviceConfig.RuntimeDirectoryMode == "0700"
      and .service.serviceConfig.Restart == "on-failure"
      and (.nativeScript | contains("pin-runtime.py") | not)
      and (.pinnedScript | contains("pin-runtime.py"))
      and (.nativeScript | contains("pi-managed-launch") or contains("native-test.env") | not)' ${bridgeModuleReport} >/dev/null
    jq -e '(.projectRootAssertions | all) and .relativeProjectRootRejected' ${bridgeModuleReport} >/dev/null
    project_config=$(jq -r '.projectRootService.serviceConfig.ExecStart | split(" --config ")[1] | split(" --credential-file ")[0]' ${bridgeModuleReport})
    jq -e '.projectRoot == "/home/operator/projects" and .roots == ["%h/projects", "%h/collab"]' "$project_config" >/dev/null
    # The host helper is installed even when the remote bridge is disabled.
    export HOME="$TMPDIR/native-helper-home"
    export PI_BRIDGE_TMUX_SOCKET="$TMPDIR/native-helper-tmux.sock"
    mkdir -m 700 "$HOME"
    for helper in $(jq -r '.helper, .offlineHelper' ${bridgeModuleReport}); do
      "$helper" list --all | jq -e '. == []' >/dev/null
    done
    test -x ${bridgePiWrapper}/bin/pi
    test -x ${bridgeLocalOnlyWrapper}/bin/pi-local-only
    test -x ${lspDisabledPiWrapper}/bin/pi
    ! grep -F '${piLspExtension}/share/pi-lsp-extension/src/index.ts' ${lspDisabledPiWrapper}/bin/pi >/dev/null
    touch "$out"
  '';

  bridgePreflightModule = lib.evalModules {
    specialArgs = { inherit pkgs; };
    modules = [
      {
        options.assertions = lib.mkOption { type = lib.types.listOf lib.types.attrs; default = [ ]; };
        options.systemd.services = lib.mkOption { type = lib.types.attrs; default = { }; };
      }
      ./bridge-chat-preflight.nix
      {
        services.pi-harness.bridgeChat.preflight = {
          enable = true;
          ownerUserId = "@owner:example.com";
          bridges.signal = {
            endpoint = "http://127.0.0.1:29328";
            credentialFile = "/var/lib/mautrix-signal/config.yaml";
            serviceUnit = "mautrix-signal.service";
          };
        };
      }
    ];
  };
  bridgePreflightReport = pkgs.writeText "bridge-preflight-module.json" (builtins.toJSON {
    assertions = map (item: item.assertion) bridgePreflightModule.config.assertions;
    service = bridgePreflightModule.config.systemd.services.pi-bridge-chat-preflight;
    rejectsStoreCredential = !(lib.all (item: item.assertion) (bridgePreflightModule.extendModules {
      modules = [ { services.pi-harness.bridgeChat.preflight.bridges.signal.credentialFile = lib.mkForce "/nix/store/unsafe-secret"; } ];
    }).config.assertions);
  });
  bridgePreflightTests = boundedCheck "pi-bridge-chat-preflight-tests" {
    nativeBuildInputs = [ (pkgs.python3.withPackages (p: [ p.pyyaml ])) pkgs.jq ];
  } ''
    ${prepareSource}
    python3 -m unittest discover -s tests -p test_bridge_chat_preflight.py -v
    jq -e '(.assertions | all) and .rejectsStoreCredential
      and .service.after == ["mautrix-signal.service"]
      and .service.serviceConfig.LoadCredential == ["signal:/var/lib/mautrix-signal/config.yaml"]
      and .service.serviceConfig.DynamicUser and .service.serviceConfig.ProtectHome
      and .service.serviceConfig.NoNewPrivileges
      and .service.serviceConfig.ProtectSystem == "strict"
      and .service.serviceConfig.IPAddressDeny == "any"
      and .service.serviceConfig.IPAddressAllow == "localhost"
      and .service.serviceConfig.TimeoutStartSec == 45
      and (.service.serviceConfig | has("EnvironmentFile") | not)' ${bridgePreflightReport}
    runner=$(jq -r .service.serviceConfig.ExecStart ${bridgePreflightReport})
    test -x "$runner"
    mkdir credentials
    printf '%s\n' '{"provisioning":{"shared_secret":"disable"}}' > credentials/signal
    CREDENTIALS_DIRECTORY="$PWD/credentials" "$runner" | jq -e '.bridges["bridge-1"].status == "provisioning_disabled" and .bridges["bridge-1"].liveMessagePath == "unverified"'
    touch "$out"
  '';

  bridgeChatModule = lib.evalModules {
    specialArgs = { inherit pkgs; };
    modules = [
      {
        options.assertions = lib.mkOption { type = lib.types.listOf lib.types.attrs; default = [ ]; };
        options.systemd.services = lib.mkOption { type = lib.types.attrs; default = { }; };
        options.users.groups = lib.mkOption { type = lib.types.attrs; default = { }; };
        options.services.pi-harness.package = lib.mkOption { type = lib.types.anything; default = { pi = piPackage; }; };
        options.systemd.tmpfiles.rules = lib.mkOption { type = lib.types.listOf lib.types.str; default = [ ]; };
      }
      ./bridge-chat.nix
      {
        services.pi-harness.bridgeChat.assistant = {
          enable = true;
          homeserver = "https://matrix.example.com";
          ownerUserId = "@owner:example.com";
          roomIds = [ "!test:example.com" ];
          matrixTokenFile = "/run/secrets/chat-matrix";
          modelUser = "operator";
          piAgentDirectory = "/home/operator/.pi/agent";
        };
      }
    ];
  };
  bridgeChatReport = pkgs.writeText "bridge-chat-module.json" (builtins.toJSON {
    assertions = map (a: a.assertion) bridgeChatModule.config.assertions;
    services = bridgeChatModule.config.systemd.services;
    filesServices = (bridgeChatModule.extendModules {
      modules = [ { services.pi-harness.bridgeChat.assistant.files.enable = true; } ];
    }).config.systemd.services;
    nativeInvitations = (bridgeChatModule.extendModules {
      modules = [ { services.pi-harness.bridgeChat.assistant.trustedBridgeBots.fixture = "@bot:example.com"; } ];
    }).config.services.pi-harness.bridgeChat.assistant.trustedBridgeBots;
    legacyAccountOptionAbsent = !(bridgeChatModule.options.services.pi-harness.bridgeChat.assistant ? managedAccountHosts);
    rejectsEmptyScope = !(lib.all (a: a.assertion) (bridgeChatModule.extendModules {
      modules = [ { services.pi-harness.bridgeChat.assistant.roomIds = lib.mkForce [ ]; } ];
    }).config.assertions);
    rejectsStoreSecret = !(lib.all (a: a.assertion) (bridgeChatModule.extendModules {
      modules = [ { services.pi-harness.bridgeChat.assistant.piAgentDirectory = lib.mkForce "/nix/store/unsafe"; } ];
    }).config.assertions);
  });
  bridgeChatTests = boundedCheck "pi-bridge-chat-tests" {
    nativeBuildInputs = [ pkgs.nodejs pkgs.jq ];
  } ''
    export HOME="$TMPDIR/home"
    mkdir -p "$HOME"
    export NODE_PATH=${piPackage}/lib/node_modules:${piPackage}/lib/node_modules/@earendil-works/pi-coding-agent/node_modules
    export BRIDGE_CHAT_PACKAGE=${import ./bridge-chat-package.nix { inherit pkgs piPackage; }}
    export PI_CHAT_IMAGE_DECODER=${lib.getExe pkgs.imagemagick}
    test ! -e "$BRIDGE_CHAT_PACKAGE/lib/managed-sessions"
    for old in account-store account-worker account-matrix account-notifications account-proof; do
      test ! -e "$BRIDGE_CHAT_PACKAGE/lib/bridge-chat/$old.js"
    done
    cp -R ${testBuild}/build "$TMPDIR/chat-tests"
    chmod -R u+w "$TMPDIR/chat-tests"
    mkdir -p "$TMPDIR/chat-tests/node_modules/@earendil-works"
    ln -s ${piPackage}/lib/node_modules/@earendil-works/pi-coding-agent "$TMPDIR/chat-tests/node_modules/@earendil-works/pi-coding-agent"
    ln -s ${piPackage}/lib/node_modules/@earendil-works/pi-coding-agent/node_modules/@earendil-works/pi-ai "$TMPDIR/chat-tests/node_modules/@earendil-works/pi-ai"
    ln -s ${piPackage}/lib/node_modules/@earendil-works/pi-coding-agent/node_modules/typebox "$TMPDIR/chat-tests/node_modules/typebox"
    ${nodeTest} --test-concurrency=4 --test-reporter=tap "$TMPDIR"/chat-tests/tests/bridge-chat-*.test.js "$TMPDIR"/chat-tests/tests/bridge-chat-*.test.mjs
    jq -e '(.assertions | all) and .rejectsEmptyScope and .rejectsStoreSecret
      and .legacyAccountOptionAbsent and .nativeInvitations == {"fixture":"@bot:example.com"}
      and (.services["pi-chat-model"].serviceConfig | has("LoadCredential") | not)
      and .services["pi-chat-model"].serviceConfig.User == "operator"
      and .services["pi-chat-model"].serviceConfig.DynamicUser == false
      and .services["pi-chat-model"].serviceConfig.ProtectHome == "tmpfs"
      and .services["pi-chat-model"].serviceConfig.ProtectKernelTunables
      and .services["pi-chat-model"].serviceConfig.ProtectKernelLogs
      and .services["pi-chat-transport"].serviceConfig.ProtectKernelTunables
      and .services["pi-chat-transport"].serviceConfig.ProtectKernelLogs
      and .services["pi-chat-model"].serviceConfig.BindPaths == ["/home/operator/.pi/agent"]
      and .services["pi-chat-model"].serviceConfig.ReadWritePaths == ["/home/operator/.pi/agent"]
      and .services["pi-chat-transport"].serviceConfig.DynamicUser
      and .services["pi-chat-transport"].serviceConfig.LoadCredential == ["matrix:/run/secrets/chat-matrix"]
      and .filesServices["pi-chat-model"].serviceConfig.ReadWritePaths == ["/home/operator/.pi/agent", "/var/lib/pi-chat-files"]
      and .filesServices["pi-chat-transport"].serviceConfig.ReadWritePaths == ["/var/lib/pi-chat-files"]
      and .filesServices["pi-chat-model"].serviceConfig.ProtectKernelTunables == false
      and .filesServices["pi-chat-model"].serviceConfig.ProtectKernelLogs == false
      and .filesServices["pi-chat-transport"].serviceConfig.ProtectKernelTunables == false
      and .filesServices["pi-chat-transport"].serviceConfig.ProtectKernelLogs == false
      and (.filesServices["pi-chat-model"].serviceConfig | has("LoadCredential") | not)
      and (.filesServices["pi-chat-model"].environment.PI_CHAT_IMAGE_DECODER | endswith("/bin/pi-chat-image"))
      and .filesServices["pi-chat-transport"].environment.PI_CHAT_IMAGE_DECODER == .filesServices["pi-chat-model"].environment.PI_CHAT_IMAGE_DECODER
      and (.services | all(.serviceConfig.ProtectSystem == "strict" and .serviceConfig.StateDirectoryMode == "0700"
        and (.serviceConfig.InaccessiblePaths | index("-/run/postgresql")) != null
        and (.serviceConfig | has("EnvironmentFile") | not)))' ${bridgeChatReport}
    touch "$out"
  '';

  workspaceModule = lib.evalModules {
    specialArgs = { inherit pkgs; };
    modules = [
      {
        options.assertions = lib.mkOption { type = lib.types.listOf lib.types.attrs; default = [ ]; };
        options.systemd.services = lib.mkOption { type = lib.types.attrs; default = { }; };
        options.users.groups = lib.mkOption { type = lib.types.attrs; default = { }; };
      }
      ./chat-workspace.nix
    ];
  };
  workspaceEnabled = workspaceModule.extendModules {
    modules = [ { services.pi-harness.bridgeChat.workspaceExecutor = {
      enable = true; projectDirectory = "/var/lib/dump-site/project"; user = "operator";
    }; } ];
  };
  workspaceReport = pkgs.writeText "chat-workspace-module.json" (builtins.toJSON {
    disabledServices = workspaceModule.config.systemd.services;
    assertions = map (a: a.assertion) workspaceEnabled.config.assertions;
    service = workspaceEnabled.config.systemd.services.pi-chat-workspace;
    rejectsRoot = !(lib.all (a: a.assertion) (workspaceEnabled.extendModules {
      modules = [ { services.pi-harness.bridgeChat.workspaceExecutor.projectDirectory = lib.mkForce "/"; } ];
    }).config.assertions);
  });
  workspaceTests = boundedCheck "pi-chat-workspace-tests" {
    nativeBuildInputs = [ pkgs.python3 pkgs.jq ];
  } ''
    cp -R ${../.} source
    chmod -R u+w source
    cd source
    python3 -B -m unittest discover -s tests -p test_chat_workspace.py -v
    python3 -B -m unittest discover -s tests -p test_chat_downloads.py -v
    jq -e '.disabledServices == {} and (.assertions | all) and .rejectsRoot
      and .service.serviceConfig.User == "operator"
      and .service.serviceConfig.RestrictAddressFamilies == ["AF_UNIX", "AF_INET", "AF_NETLINK"]
      and .service.serviceConfig.PrivateNetwork
      and .service.serviceConfig.ProtectSystem == "strict"
      and .service.serviceConfig.NoNewPrivileges
      and .service.serviceConfig.ProtectKernelTunables == false
      and .service.serviceConfig.ProtectKernelLogs == false
      and .service.serviceConfig.ReadWritePaths == ["/var/lib/dump-site/project"]
      and (.service.serviceConfig | has("LoadCredential") | not)
      and (.service.serviceConfig | has("EnvironmentFile") | not)' ${workspaceReport}
    test -x ${import ./chat-workspace-package.nix { inherit pkgs; }}/bin/pi-chat-workspace
    touch "$out"
  '';

  deterministicChecks = {
    chat-workspace = workspaceTests;
    bridge-chat = bridgeChatTests;
    bridge-chat-preflight = bridgePreflightTests;
    source-contracts = sourceContracts;
    schema-contracts = schemaContracts;
    typescript-build = testBuild;
    unit-tests = unitTests;
    pi-r-integration = piRIntegration;
    eval-self-test = evalTests;
    package-contracts = packageContracts;
    module-contracts = moduleContracts;
  };

  verify = boundedCheck "pi-harness-verify" { } ''
    mkdir -p "$out"
    ${lib.concatMapStringsSep "\n" (name: ''ln -s ${deterministicChecks.${name}} "$out/${name}"'') (builtins.attrNames deterministicChecks)}
    printf '%s\n' ${lib.concatMapStringsSep " " lib.escapeShellArg (builtins.attrNames deterministicChecks)} > "$out/checks"
  '';

  verifyApp = pkgs.writeShellApplication {
    name = "verify";
    text = ''
      echo "pi-harness deterministic verification passed:"
      while IFS= read -r check; do printf '  %s\n' "$check"; done < ${verify}/checks
    '';
  };

  verifyLspLiveApp = pkgs.writeShellApplication {
    name = "verify-lsp-live";
    runtimeInputs = [ pkgs.coreutils pkgs.nodejs ] ++ lspPackages;
    text = ''
      set -euo pipefail
      work=$(mktemp -d)
      trap 'rm -rf "$work"' EXIT
      cp -R --no-preserve=mode ${testBuild}/source/. "$work/"
      cd "$work"
      export NODE_PATH=${piPackage}/lib/node_modules/@earendil-works/pi-coding-agent/node_modules:${piPackage}/lib/node_modules/@mariozechner/pi-coding-agent/node_modules
      for command_name in \
        typescript-language-server rust-analyzer ocamllsp nil pyright-langserver \
        gopls jdtls clangd lua-language-server bash-language-server \
        vscode-json-language-server vscode-html-language-server vscode-css-language-server \
        yaml-language-server docker-langserver taplo marksman terraform-ls; do
        command -v "$command_name" >/dev/null
      done
      PI_LSP_EXTENSION=${piLspExtension}/share/pi-lsp-extension \
        PI_LSP_EXTENSION_SOURCE=${piLspExtension}/share/pi-lsp-extension/src \
        timeout --kill-after=5s 180s ${nodeTest} ${testBuild}/build/tests/lsp-live.test.js
    '';
  };
  verifyFilesLiveApp = pkgs.writeShellApplication {
    name = "verify-chat-files-live";
    text = ''
      exec ${pkgs.python3}/bin/python3 -I -B ${../tests/chat-files-live.py} ${import ./chat-files-package.nix { inherit pkgs; }}
    '';
  };
  verifyWorkspaceLiveApp = pkgs.writeShellApplication {
    name = "verify-chat-workspace-live";
    text = ''
      exec ${pkgs.python3}/bin/python3 -I -B ${../tests/chat-workspace-live.py} ${import ./chat-workspace-package.nix {
        inherit pkgs;
        commands.probe = [ (pkgs.writeShellScript "workspace-command-probe" ''
          test -f /workspace/hello.txt
          test -z "''${PI_WORKSPACE_SECRET_CANARY:-}"
          printf 'host-approved command works\n'
        '') ];
      }}/bin/pi-chat-workspace probe
    '';
  };
in
{
  checks = deterministicChecks // { inherit verify; };
  inherit verifyApp verifyLspLiveApp verifyWorkspaceLiveApp verifyFilesLiveApp;
}
