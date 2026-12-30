package work.tokenpro.client;

import java.io.BufferedInputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import java.nio.file.attribute.BasicFileAttributes;
import java.time.Instant;
import java.util.*;
import java.util.regex.Pattern;

/** Creates a fresh model context in the same rollout while preserving the original transcript. */
final class CodexOfficialContext {
    private static final String CHECKPOINT = "TokenPro: official channel context handoff";
    private static final Pattern ROUTED_MODEL = Pattern.compile("tp-g[0-9]+-.+");
    private static final int MAX_MESSAGES = 120;
    private static final int MAX_CONTEXT_CHARS = 32_000;

    interface ProviderIndex {
        void synchronize(Path home, String provider, List<String> threadIds) throws Exception;
    }

    private record Changed(Path path, Path backup, BasicFileAttributes replacement, String threadId) {}
    private final List<Changed> changed = new ArrayList<>();

    static void syncProviderIndex(Path home, String provider, List<String> ids) throws Exception {
        if (ids.isEmpty()) return;
        try (CodexAppServerRpc rpc = new CodexAppServerRpc(home, Platform.codexContextExecutable())) {
            for (String id : ids) {
                Map<String,Object> result = rpc.call("thread/resume", Map.of(
                    "threadId", id, "modelProvider", provider, "excludeTurns", true));
                if (!provider.equals(result.get("modelProvider"))) throw new IOException("Codex 未保存对话渠道");
                rpc.call("thread/unsubscribe", Map.of("threadId", id));
            }
        }
    }

    List<String> migratedProviders() {
        return changed.stream().map(Changed::threadId).filter(Objects::nonNull).toList();
    }

    void prepare(Path home) throws IOException {
        Path sessions = home.resolve("sessions");
        if (!Files.isDirectory(sessions, LinkOption.NOFOLLOW_LINKS)) return;
        try (var paths = Files.walk(sessions)) {
            for (Path path : paths.filter(CodexOfficialContext::isRollout).toList()) {
                prepareRollout(path);
            }
        }
    }

    private static boolean isRollout(Path file) {
        String name = file.getFileName().toString();
        return name.startsWith("rollout-") && name.endsWith(".jsonl")
            && Files.isRegularFile(file, LinkOption.NOFOLLOW_LINKS);
    }

    private void prepareRollout(Path file) throws IOException {
        BasicFileAttributes before = attributes(file);
        Deque<Map<String,Object>> messages = new ArrayDeque<>();
        Deque<Integer> lengths = new ArrayDeque<>();
        int size = 0;
        boolean needsHandoff = false;
        boolean paginated;
        long lastOrdinal = -1;
        long lastWindow = 0;
        int obsoleteTailBytes = 0;
        Map<String,Object> session;
        try (var reader = Files.newBufferedReader(file, StandardCharsets.UTF_8)) {
            String first = reader.readLine();
            if (first == null) return;
            session = Json.object(Json.parse(first));
            if (!ordinarySession(session)) return;
            Map<String,Object> meta = Json.object(session.get("payload"));
            paginated = "paginated".equals(meta.get("history_mode"));
            if (session.get("ordinal") instanceof Number ordinal) lastOrdinal = ordinal.longValue();
            for (String line; (line = reader.readLine()) != null;) {
                if (line.isBlank()) continue;
                Map<String,Object> entry = Json.object(Json.parse(line));
                Map<String,Object> payload = Json.object(entry.get("payload"));
                if (obsoleteTailBytes != 0)
                    throw new IOException("旧版 TokenPro 续接记录后已有新数据，已停止自动修改");
                if (entry.get("ordinal") instanceof Number ordinal) lastOrdinal = ordinal.longValue();
                if ("compacted".equals(entry.get("type")) && payload.get("window_number") instanceof Number window)
                    lastWindow = window.longValue();
                if ("turn_context".equals(entry.get("type"))
                        && ROUTED_MODEL.matcher(Objects.toString(payload.get("model"), "")).matches()) {
                    needsHandoff = true;
                } else if ("compacted".equals(entry.get("type")) && CHECKPOINT.equals(payload.get("message"))) {
                    if (paginated && !entry.containsKey("ordinal")) {
                        // v1.3.73 wrote this last record with a leading and trailing LF.
                        obsoleteTailBytes = line.getBytes(StandardCharsets.UTF_8).length + 2;
                        needsHandoff = true;
                    } else {
                        needsHandoff = false;
                    }
                } else if ("response_item".equals(entry.get("type")) && "message".equals(payload.get("type"))) {
                    String role = Objects.toString(payload.get("role"), "");
                    if (!"user".equals(role) && !"assistant".equals(role)) continue;
                    String text = visibleText(payload, role);
                    if (text.isBlank()) continue;

                    String kind = "user".equals(role) ? "input_text" : "output_text";
                    messages.addLast(Map.of("type", "message", "role", role,
                        "content", List.of(Map.of("type", kind, "text", text))));
                    lengths.addLast(text.length());
                    size += text.length();
                    while (size > MAX_CONTEXT_CHARS || messages.size() > MAX_MESSAGES) {
                        messages.removeFirst();
                        size -= lengths.removeFirst();
                    }
                }
            }
        } catch (IllegalArgumentException malformed) {
            // A foreign or incomplete rollout is outside the migration.
            return;
        }
        if (!needsHandoff || messages.isEmpty()) return;
        Map<String,Object> payload = new LinkedHashMap<>(Map.of(
            "message", CHECKPOINT, "replacement_history", List.copyOf(messages)));
        Map<String,Object> record = new LinkedHashMap<>(Map.of(
            "timestamp", Instant.now().toString(), "type", "compacted", "payload", payload));
        if (paginated) {
            if (lastOrdinal < 0) return;
            record.put("ordinal", Math.incrementExact(lastOrdinal));
            payload.put("window_number", Math.incrementExact(lastWindow));
        }
        byte[] checkpoint = ("\n" + Json.stringify(record) + "\n").getBytes(StandardCharsets.UTF_8);
        replace(file, before, session, checkpoint, obsoleteTailBytes);
    }

    private void replace(Path file, BasicFileAttributes before, Map<String,Object> session,
                         byte[] checkpoint, int obsoleteTailBytes) throws IOException {
        Path backup = Files.createTempFile(file.getParent(), ".tokenpro-context-backup-", ".tmp");
        Path replacement = null;
        boolean installed = false;
        String threadId = null;
        try {
            Files.copy(file, backup, StandardCopyOption.COPY_ATTRIBUTES, StandardCopyOption.REPLACE_EXISTING);
            replacement = Files.createTempFile(file.getParent(), ".tokenpro-context-", ".tmp");
            Files.copy(backup, replacement, StandardCopyOption.COPY_ATTRIBUTES, StandardCopyOption.REPLACE_EXISTING);
            Map<String,Object> meta = Json.object(session.get("payload"));
            if ("tokenpro".equals(meta.get("model_provider"))) {
                try {
                    threadId = UUID.fromString(Objects.toString(meta.get("id"), "")).toString();
                } catch (IllegalArgumentException missingThreadId) {
                    return;
                }
                meta.put("model_provider", "openai");
                try (var input = new BufferedInputStream(Files.newInputStream(backup));
                     var output = Files.newOutputStream(replacement, StandardOpenOption.TRUNCATE_EXISTING)) {
                    for (int next; (next = input.read()) != -1 && next != '\n';) {}
                    output.write((Json.stringify(session) + "\n").getBytes(StandardCharsets.UTF_8));
                    input.transferTo(output);
                }
            }
            if (obsoleteTailBytes > 0) {
                try (var channel = java.nio.channels.FileChannel.open(replacement, StandardOpenOption.WRITE)) {
                    channel.truncate(channel.size() - obsoleteTailBytes);
                }
            }
            Files.write(replacement, checkpoint, StandardOpenOption.APPEND);
            if (!sameFileState(file, before))
                throw new IOException("Codex 对话仍在写入，无法安全切换");
            BasicFileAttributes after = attributes(replacement);
            Files.move(replacement, file, StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING);
            installed = true;
            changed.add(new Changed(file, backup, after, threadId));
        } finally {
            if (replacement != null) Files.deleteIfExists(replacement);
            if (!installed) Files.deleteIfExists(backup);
        }
    }

    void commit() {
        for (Changed change : changed) {
            try { Files.deleteIfExists(change.backup()); }
            catch (IOException failure) { change.backup().toFile().deleteOnExit(); }
        }
    }

    void rollback() throws IOException {
        IOException failure = null;
        for (Changed change : changed.reversed()) {
            try {
                if (!sameFileState(change.path(), change.replacement()))
                    throw new IOException("Codex 已追加新消息，原文件备份位于 " + change.backup());
                Files.move(change.backup(), change.path(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING);
            } catch (IOException error) {
                if (failure == null) failure = error;
                else failure.addSuppressed(error);
            }
        }
        if (failure != null) throw failure;
    }

    private static BasicFileAttributes attributes(Path file) throws IOException {
        return Files.readAttributes(file, BasicFileAttributes.class, LinkOption.NOFOLLOW_LINKS);
    }

    private static boolean sameFileState(Path file, BasicFileAttributes before) throws IOException {
        BasicFileAttributes current = attributes(file);
        return current.isRegularFile() && current.size() == before.size()
            && current.lastModifiedTime().equals(before.lastModifiedTime())
            && Objects.equals(current.fileKey(), before.fileKey());
    }

    private static boolean ordinarySession(Map<String,Object> entry) {
        Map<String,Object> meta = Json.object(entry.get("payload"));
        String provider = Objects.toString(meta.get("model_provider"), "");
        String source = Objects.toString(meta.get("source"), "").toLowerCase(Locale.ROOT);
        String kind = Objects.toString(meta.get("thread_source"), "");
        return "session_meta".equals(entry.get("type"))
            && Set.of("openai", "tokenpro").contains(provider)
            && !source.contains("subagent") && (kind.isBlank() || "user".equals(kind));
    }

    private static String visibleText(Map<String,Object> message, String role) {
        String kind = "user".equals(role) ? "input_text" : "output_text";
        StringBuilder visible = new StringBuilder();
        for (Object item : ClaudeAdapter.list(message.get("content"))) {
            Map<String,Object> part = Json.object(item);
            if (kind.equals(part.get("type")) && part.get("text") instanceof String text) {
                if (!visible.isEmpty()) visible.append('\n');
                int end = Math.min(text.length(), MAX_CONTEXT_CHARS - visible.length());
                if (end > 0 && end < text.length() && Character.isHighSurrogate(text.charAt(end - 1))) end--;
                visible.append(text, 0, end);
                if (end < text.length() || visible.length() == MAX_CONTEXT_CHARS) break;
            }
        }
        return visible.toString();
    }
}
