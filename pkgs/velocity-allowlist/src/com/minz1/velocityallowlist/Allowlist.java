package com.minz1.velocityallowlist;

import com.google.gson.JsonElement;
import com.google.gson.JsonObject;
import com.google.gson.JsonParser;
import com.google.gson.JsonPrimitive;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.attribute.BasicFileAttributes;
import java.util.HashSet;
import java.util.Objects;
import java.util.Set;
import java.util.UUID;
import java.util.concurrent.TimeUnit;
import java.util.function.Consumer;
import java.util.regex.Pattern;

public final class Allowlist {
    private static final Pattern UUID_PATTERN = Pattern.compile(
            "[0-9a-fA-F]{32}|[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}");

    private record Stamp(long modifiedNanos, long size, Object fileKey) {}

    private final Path file;
    private final Consumer<String> info;
    private final Consumer<String> warn;

    private volatile Set<UUID> allowed = Set.of();
    private Stamp loaded;
    private String lastFailure;

    public Allowlist(Path file, Consumer<String> info, Consumer<String> warn) {
        this.file = file;
        this.info = info;
        this.warn = warn;
    }

    public boolean allows(UUID uuid) {
        refresh();
        return allowed.contains(uuid);
    }

    public synchronized void refresh() {
        try {
            BasicFileAttributes attributes = Files.readAttributes(file, BasicFileAttributes.class);
            Stamp stamp = new Stamp(
                    attributes.lastModifiedTime().to(TimeUnit.NANOSECONDS),
                    attributes.size(),
                    attributes.fileKey());
            if (Objects.equals(stamp, loaded)) {
                return;
            }
            Set<UUID> parsed = parse(Files.readString(file, StandardCharsets.UTF_8));
            allowed = parsed;
            loaded = stamp;
            lastFailure = null;
            info.accept("Loaded " + parsed.size() + " allowlisted players from " + file);
        } catch (IOException | RuntimeException e) {
            loaded = null;
            String failure = e.toString();
            if (!failure.equals(lastFailure)) {
                lastFailure = failure;
                warn.accept("Cannot load " + file + ", keeping " + allowed.size() + " previously loaded players: "
                        + failure);
            }
        }
    }

    static Set<UUID> parse(String json) {
        JsonElement root = JsonParser.parseString(json);
        if (!root.isJsonArray()) {
            throw new IllegalArgumentException("top level is not an array");
        }
        Set<UUID> result = new HashSet<>();
        for (JsonElement element : root.getAsJsonArray()) {
            if (!element.isJsonObject()) {
                throw new IllegalArgumentException("entry is not an object");
            }
            JsonObject entry = element.getAsJsonObject();
            requireString(entry, "name");
            result.add(parseUuid(requireString(entry, "uuid")));
        }
        return Set.copyOf(result);
    }

    private static String requireString(JsonObject entry, String key) {
        if (entry.get(key) instanceof JsonPrimitive value && value.isString()) {
            return value.getAsString();
        }
        throw new IllegalArgumentException("entry has no string " + key);
    }

    private static UUID parseUuid(String text) {
        if (!UUID_PATTERN.matcher(text).matches()) {
            throw new IllegalArgumentException("malformed uuid");
        }
        String hex = text.replace("-", "");
        return new UUID(
                Long.parseUnsignedLong(hex.substring(0, 16), 16), Long.parseUnsignedLong(hex.substring(16), 16));
    }
}
