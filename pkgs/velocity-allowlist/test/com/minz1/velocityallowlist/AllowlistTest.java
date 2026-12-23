package com.minz1.velocityallowlist;

import com.velocitypowered.api.event.connection.LoginEvent;
import com.velocitypowered.api.proxy.Player;
import java.io.IOException;
import java.lang.reflect.Proxy;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import org.slf4j.helpers.NOPLogger;

public final class AllowlistTest {
    private static final UUID ALICE = UUID.fromString("069a79f4-44e9-4726-a5be-fca90e38aaf5");
    private static final UUID BOB = UUID.fromString("853c80ef-3c37-49fd-aa49-938b674adae6");
    private static final UUID MALLORY = UUID.fromString("61699b2e-d327-4a01-9f1e-0ea8c3f06bc6");

    private final List<String> warnings = new ArrayList<>();
    private final Path directory;
    private final Path file;

    private AllowlistTest(Path directory) {
        this.directory = directory;
        this.file = directory.resolve("whitelist.json");
    }

    public static void main(String[] args) throws IOException {
        allowedAndUnknown();
        uuidSpellings();
        hotReload();
        corruptKeepsLastGood();
        missingOnBootFailsClosed();
        invalidOnBootFailsClosed();
        emptyArrayDeniesEveryone();
        loginEvent();
        System.out.println("velocity-allowlist tests passed");
    }

    private static AllowlistTest fresh() throws IOException {
        return new AllowlistTest(Files.createTempDirectory("allowlist"));
    }

    private Allowlist allowlist() {
        return new Allowlist(file, message -> {}, warnings::add);
    }

    private static String entry(String uuid) {
        return "{\"uuid\":\"" + uuid + "\",\"name\":\"player\"}";
    }

    private static String list(UUID... uuids) {
        List<String> entries = new ArrayList<>();
        for (UUID uuid : uuids) {
            entries.add(entry(uuid.toString()));
        }
        return "[" + String.join(",", entries) + "]";
    }

    private void write(String content) throws IOException {
        Path temporary = Files.writeString(directory.resolve("next"), content);
        Files.move(temporary, file, StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING);
    }

    private static void check(boolean condition, String message) {
        if (!condition) {
            throw new AssertionError(message);
        }
    }

    private static void allowedAndUnknown() throws IOException {
        AllowlistTest test = fresh();
        test.write(list(ALICE));
        Allowlist allowlist = test.allowlist();
        check(allowlist.allows(ALICE), "listed uuid denied");
        check(!allowlist.allows(MALLORY), "unknown uuid allowed");
    }

    private static void uuidSpellings() throws IOException {
        AllowlistTest test = fresh();
        test.write("[" + entry(ALICE.toString().toUpperCase()) + ","
                + entry(BOB.toString().replace("-", "").toUpperCase()) + "]");
        Allowlist allowlist = test.allowlist();
        check(allowlist.allows(ALICE), "upper case uuid not matched");
        check(allowlist.allows(BOB), "undashed uuid not matched");
        check(!allowlist.allows(MALLORY), "unknown uuid allowed");
    }

    private static void hotReload() throws IOException {
        AllowlistTest test = fresh();
        test.write(list(ALICE));
        Allowlist allowlist = test.allowlist();
        check(!allowlist.allows(BOB), "bob allowed before being added");
        test.write(list(ALICE, BOB));
        check(allowlist.allows(BOB), "added uuid not picked up");
        test.write(list(BOB));
        check(!allowlist.allows(ALICE), "removed uuid still allowed");
        Files.writeString(test.file, list(MALLORY, BOB));
        check(allowlist.allows(MALLORY), "in place rewrite not picked up");
    }

    private static void corruptKeepsLastGood() throws IOException {
        AllowlistTest test = fresh();
        test.write(list(ALICE));
        Allowlist allowlist = test.allowlist();
        check(allowlist.allows(ALICE), "listed uuid denied");
        String[] broken = {
            "",
            "[{\"uuid\":",
            "{}",
            "[1]",
            list(BOB) + " trailing",
            "[{\"uuid\":\"" + BOB + "\"}]",
            "[{\"uuid\":\"1-1-1-1-1\",\"name\":\"player\"}]",
            "[" + entry(BOB.toString()) + "," + entry("not-a-uuid") + "]",
        };
        for (String content : broken) {
            test.write(content);
            check(allowlist.allows(ALICE), "last good list lost on: " + content);
            check(!allowlist.allows(BOB), "partially applied: " + content);
        }
        check(!test.warnings.isEmpty(), "no warning for corrupt file");
        int warned = test.warnings.size();
        allowlist.allows(ALICE);
        check(test.warnings.size() == warned, "unchanged corrupt file warned twice");
        Files.delete(test.file);
        check(allowlist.allows(ALICE), "last good list lost on deleted file");
        test.write(list(BOB));
        check(allowlist.allows(BOB) && !allowlist.allows(ALICE), "no recovery after corrupt file");
    }

    private static void missingOnBootFailsClosed() throws IOException {
        AllowlistTest test = fresh();
        Allowlist allowlist = test.allowlist();
        check(!allowlist.allows(ALICE), "missing file opened the server");
        check(!test.warnings.isEmpty(), "no warning for missing file");
        test.write(list(ALICE));
        check(allowlist.allows(ALICE), "file created after boot not picked up");
    }

    private static void invalidOnBootFailsClosed() throws IOException {
        AllowlistTest test = fresh();
        test.write("[{");
        check(!test.allowlist().allows(ALICE), "corrupt file opened the server");
    }

    private static void emptyArrayDeniesEveryone() throws IOException {
        AllowlistTest test = fresh();
        test.write(list(ALICE));
        Allowlist allowlist = test.allowlist();
        check(allowlist.allows(ALICE), "listed uuid denied");
        test.write("[]");
        check(!allowlist.allows(ALICE), "empty list did not revoke");
    }

    private static Player player(UUID uuid) {
        return (Player) Proxy.newProxyInstance(
                Player.class.getClassLoader(), new Class<?>[] {Player.class}, (proxy, method, arguments) -> {
                    return switch (method.getName()) {
                        case "getUniqueId" -> {
                            if (uuid == null) {
                                throw new IllegalStateException("no uuid");
                            }
                            yield uuid;
                        }
                        case "getUsername" -> "player";
                        default -> null;
                    };
                });
    }

    private static void loginEvent() throws IOException {
        AllowlistTest test = fresh();
        test.write(list(ALICE));
        VelocityAllowlistPlugin plugin = new VelocityAllowlistPlugin(NOPLogger.NOP_LOGGER, test.file);

        LoginEvent allowed = new LoginEvent(player(ALICE), null);
        plugin.onLogin(allowed);
        check(allowed.getResult().isAllowed(), "listed player denied");

        LoginEvent denied = new LoginEvent(player(MALLORY), null);
        plugin.onLogin(denied);
        check(!denied.getResult().isAllowed(), "unknown player allowed");
        check(denied.getResult().getReasonComponent().isPresent(), "denial has no kick message");

        AllowlistTest empty = fresh();
        LoginEvent noList = new LoginEvent(player(ALICE), null);
        new VelocityAllowlistPlugin(NOPLogger.NOP_LOGGER, empty.file).onLogin(noList);
        check(!noList.getResult().isAllowed(), "login allowed without any list");
    }
}
