package work.tokenpro.client;

import java.io.IOException;
import java.nio.file.*;
import java.net.Proxy;
import java.util.*;

final class ChannelSwitchTest {
    static int run() throws Exception {
        Path root = Files.createTempDirectory("tokenpro-switch-test-");
        SecureStore store = new SecureStore(root.resolve("settings"));
        Path config = root.resolve("profile/config.toml");
        Files.createDirectories(config.getParent());
        String originalConfig = "approval_policy=\"on-request\"\n# openai official baseline\n";
        Files.writeString(config, originalConfig);
        String officialAuth = "{\"auth_mode\":\"chatgpt\",\"tokens\":{\"refresh_token\":\"fixture-refresh\"}}";
        Files.writeString(config.resolveSibling("auth.json"), officialAuth);
        require(CodexChannelState.detect(config).channel().equals("official"), "official state is detected from config and auth together");
        Path message = root.resolve("profile/messages.jsonl");
        Files.writeString(message, "old message\n");
        ChannelSettingsBackup backup = new ChannelSettingsBackup(store, config);
        Files.writeString(config, "changed\n");
        Files.writeString(message, "new message\n", StandardOpenOption.APPEND);
        store.write("codex-selected.json", "new setting");
        backup.restore();
        require(Files.readString(config).equals(originalConfig), "settings restored");
        require(Files.readString(message).equals("old message\nnew message\n"), "new messages survive restoration");
        require(store.read("codex-selected.json").isEmpty(), "new settings removed on rollback");
        try (var paths = Files.walk(backup.location())) {
            for (Path path : paths.filter(Files::isRegularFile).toList())
                require(!Files.readString(path).contains("old message"), "backup excludes conversation content");
        }
        List<String> steps = new ArrayList<>();
        try {
            CodexChannelSwitch.run(store, config, CodexChannel.tokenPro(), List.of("model"), () -> steps.add("stop"), () -> {
                steps.add("write"); Files.writeString(config, "partial"); throw new Exception("injected write failure");
            }, () -> steps.add("start"));
            throw new AssertionError("failure was hidden");
        } catch (Exception expected) {
            require(steps.equals(List.of("stop", "write", "stop", "start")), "failed write restores and restarts the previous channel");
            require(Files.readString(config).equals(originalConfig), "partial configuration is rolled back");
            require(Files.readString(config.resolveSibling("auth.json")).equals(officialAuth), "official auth survives rollback");
        }
        steps.clear();
        CodexChannelSwitch.run(store, config, CodexChannel.tokenPro(), List.of("model"), () -> steps.add("stop"),
            () -> { steps.add("write"); writeTokenPro(config, "model"); }, () -> steps.add("start"));
        require(steps.equals(List.of("stop", "write", "start")), "switch stops after the verified restart without history maintenance");
        String activeConfig = Files.readString(config);
        require(CodexChannelState.detect(config).channel().equals("named-provider:tokenpro:tokenpro.work"),
            "TokenPro provider state is detected from its endpoint and API-key auth");
        steps.clear();
        int[] overwritingStarts = {0};
        try {
            CodexChannelSwitch.run(store, config, CodexChannel.tokenPro(), List.of("model"), () -> steps.add("stop"),
                () -> { steps.add("write"); writeTokenPro(config, "replacement-model"); }, () -> {
                    steps.add("start");
                    if (overwritingStarts[0]++ == 0) Files.writeString(config, "model_provider='openai'\n");
                });
            throw new AssertionError("post-start overwrite was hidden");
        } catch (IOException expected) {
            require(expected.getMessage().contains("已恢复原配置"), "post-start overwrite reports a completed rollback");
            require(Files.readString(config).equals(activeConfig), "a route overwritten during startup is detected and rolled back");
            require(Files.readString(config.resolveSibling("models_cache.json")).contains("\"slug\":\"model\""),
                "rollback restores the model cache together with config and auth");
        }
        steps.clear();
        int[] starts = {0};
        try {
            CodexChannelSwitch.run(store, config, CodexChannel.tokenPro(), List.of("model"), () -> steps.add("stop"),
                () -> { steps.add("write"); writeTokenPro(config, "replacement-model"); },
                () -> { steps.add("start"); if (starts[0]++ == 0) throw new IOException("launcher unavailable"); });
            throw new AssertionError("startup failure was hidden");
        } catch (IOException expected) {
            require(expected.getMessage().contains("已恢复原配置"), "startup failure reports completed rollback");
        }
        require(steps.equals(List.of("stop", "write", "start", "stop", "start")), "startup failure rolls back before restarting the prior channel");
        require(Files.readString(config).equals(activeConfig), "startup failure restores the previous complete channel");
        steps.clear();
        try {
            CodexChannelSwitch.run(store, config, CodexChannel.tokenPro(), List.of("model"),
                () -> { steps.add("stop"); throw new IOException("busy"); }, () -> steps.add("write"),
                () -> steps.add("start"));
            throw new AssertionError("stop failure was hidden");
        } catch (IOException expected) {
            require(expected.getMessage().contains("配置未修改") && steps.equals(List.of("stop")),
                "a stop failure never enters the mutation or rollback phases");
        }
        steps.clear();
        try {
            ChannelSettingsBackup.switchClaude(store, true, () -> steps.add("stop"),
                () -> { steps.add("write"); store.write(ClaudeBridgeConfig.FILE, "new channel"); },
                () -> { steps.add("start"); throw new IOException("terminal unavailable"); }, () -> steps.add("rollback"));
            throw new AssertionError("Claude startup failure was hidden");
        } catch (ManualStartRequiredException expected) {
            require(expected.getMessage().contains("不会回滚"), "Claude manual startup guidance is explicit");
        }
        require(steps.equals(List.of("stop", "write", "start")), "Claude startup failure does not run rollback");
        require(store.read(ClaudeBridgeConfig.FILE).orElse("").equals("new channel"), "Claude channel survives startup failure");
        require(OfficialConnectionCheck.proxy(Map.of("HTTPS_PROXY", "http://127.0.0.1:9999")).type() == Proxy.Type.HTTP, "HTTP proxy recognized");
        require(OfficialConnectionCheck.proxy(Map.of("ALL_PROXY", "socks5://127.0.0.1:9999")).type() == Proxy.Type.SOCKS, "SOCKS proxy recognized");
        try { OfficialConnectionCheck.proxy(Map.of("HTTPS_PROXY", "invalid")); throw new AssertionError("bad proxy accepted"); }
        catch (java.io.IOException expected) {}
        require(ClientReconnect.managedCliMatches("codex", "/bin/codex", List.of("-c", "tokenpro_profile=/scope/catalog.json"), "/scope/catalog.json"), "official CLI profile remains identifiable");
        Path rollout = config.getParent().resolve("sessions/2026/12/30/rollout-fixture.jsonl");
        Files.createDirectories(rollout.getParent());
        String transcript = """
            {"type":"session_meta","payload":{"model_provider":"openai","source":"vscode","thread_source":"user"}}
            {"type":"turn_context","payload":{"model":"tp-g16-fixture"}}
            {"type":"response_item","payload":{"type":"message","id":"msg_fixture","role":"user","content":[{"type":"input_text","text":"Visible request"}]}}
            {"type":"response_item","payload":{"type":"reasoning","id":"rs_fixture","summary":[],"encrypted_content":"opaque-fixture"}}
            {"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Visible reply"}]}}
            {"type":"turn_context","payload":{"model":"gpt-5.5"}}
            """;
        Files.writeString(rollout, transcript);
        Path managedRollout = rollout.resolveSibling("rollout-tokenpro-fixture.jsonl");
        String managedId = "a73b95ff-8cff-4d81-9e1d-da568676b824";
        var indexChanges = new ArrayList<String>();
        CodexOfficialContext.ProviderIndex index = (home, provider, ids) -> {
            require(ids.equals(List.of(managedId)), "only the converted provider is reindexed");
            indexChanges.add(provider);
        };
        String managedTranscript = transcript.replace("\"payload\":{\"model_provider", "\"payload\":{\"id\":\"" + managedId + "\",\"model_provider").replace("\"model_provider\":\"openai\"", "\"model_provider\":\"tokenpro\"");
        Files.writeString(managedRollout, managedTranscript);
        try {
            CodexChannelSwitch.run(store, config, CodexChannel.official(), List.of(), () -> {},
                () -> {
                    CodexChannelState.restoreOfficialAuth(store, config);
                    Files.deleteIfExists(config);
                }, () -> { throw new IOException("injected startup failure"); }, index);
            throw new AssertionError("startup failure was hidden");
        } catch (IOException expected) {
            require(Files.readString(rollout).equals(transcript) && Files.readString(managedRollout).equals(managedTranscript),
                "failed official switch rolls back the checkpoint and provider metadata");
            require(indexChanges.equals(List.of("openai", "tokenpro")), "failed switch restores the provider index");
            indexChanges.clear();
        }
        steps.clear();
        CodexChannelSwitch.run(store, config, CodexChannel.official(), List.of(), () -> steps.add("stop"), () -> {
            steps.add("write");
            CodexChannelState.restoreOfficialAuth(store, config);
            Files.deleteIfExists(config);
            CodexChannelState.markOfficialCacheStale(config);
        }, () -> steps.add("start"), index);
        require(steps.equals(List.of("stop", "write", "start")), "official switch accepts Codex regenerating config.toml after launch");
        require(!Files.exists(config) && CodexChannelState.detect(config).channel().equals("official"),
            "official mode is valid with restored auth and no config.toml");
        String migrated = Files.readString(rollout);
        require(migrated.startsWith(transcript), "the original transcript stays byte-for-byte intact");
        String managed = Files.readString(managedRollout);
        int firstLineEnd = managed.indexOf('\n');
        require(managed.substring(0, firstLineEnd).contains("\"model_provider\":\"openai\"")
            && managed.substring(firstLineEnd).startsWith(managedTranscript.substring(managedTranscript.indexOf('\n'))),
            "TokenPro provider metadata migrates to OpenAI while preserving all original messages");
        String checkpoint = migrated.substring(transcript.length());
        require(checkpoint.contains("Visible request") && checkpoint.contains("Visible reply")
            && !checkpoint.contains("rs_fixture") && !checkpoint.contains("opaque-fixture") && !checkpoint.contains("msg_fixture"),
            "official switch uses the visible messages as fresh context");
        new CodexOfficialContext().prepare(config.getParent());
        require(Files.readString(rollout).equals(migrated), "repeating official preparation is idempotent");
        require(indexChanges.equals(List.of("openai")), "official switch updates the existing provider index");
        Path paginated = rollout.resolveSibling("rollout-paginated-fixture.jsonl");
        String paginatedTranscript = transcript.replaceFirst("\"model_provider\"", "\"history_mode\":\"paginated\",\"model_provider\"")
            .replaceFirst("\"type\":\"turn_context\"", "\"ordinal\":42,\"type\":\"turn_context\"");
        Files.writeString(paginated, paginatedTranscript + checkpoint);
        var paginatedContext = new CodexOfficialContext();
        paginatedContext.prepare(config.getParent());
        paginatedContext.commit();
        String paginatedHistory = Files.readString(paginated);
        require(paginatedHistory.startsWith(paginatedTranscript), "repair preserves the original paginated prefix");
        Map<String,Object> paginatedCheckpoint = Json.object(Json.parse(paginatedHistory.substring(paginatedTranscript.length()).strip()));
        require(((Number) paginatedCheckpoint.get("ordinal")).longValue() == 43
            && ((Number) Json.object(paginatedCheckpoint.get("payload")).get("window_number")).longValue() == 1,
            "paginated checkpoint repairs a previous TokenPro checkpoint and allocates ordinal and window");
        return 32;
    }
    private static void writeTokenPro(Path config, String model) throws Exception {
        Files.writeString(config, "# >>> tokenpro-codex\nmodel=\"" + model + "\"\nmodel_provider=\"tokenpro\"\n"
            + "openai_base_url=\"https://tokenpro.work/v1\"\n[model_providers.tokenpro]\n"
            + "base_url=\"https://tokenpro.work/v1\"\n# <<< tokenpro-codex\n");
        Files.writeString(config.resolveSibling("auth.json"), "{\"auth_mode\":\"apikey\",\"OPENAI_API_KEY\":\"fixture-key\"}");
        Files.writeString(config.resolveSibling("models_cache.json"), "{\"models\":[{\"slug\":\"" + model + "\"}]}");
    }
    private static void require(boolean value, String message) { if (!value) throw new AssertionError(message); }
}
