package com.minz1.velocityallowlist;

import com.google.inject.Inject;
import com.velocitypowered.api.event.ResultedEvent.ComponentResult;
import com.velocitypowered.api.event.Subscribe;
import com.velocitypowered.api.event.connection.LoginEvent;
import com.velocitypowered.api.event.proxy.ProxyInitializeEvent;
import com.velocitypowered.api.plugin.Plugin;
import com.velocitypowered.api.proxy.Player;
import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import net.kyori.adventure.text.Component;
import org.slf4j.Logger;

@Plugin(id = "velocity-allowlist", name = "Velocity Allowlist", version = "1.0.0", authors = "minz1")
public final class VelocityAllowlistPlugin {
    static final String FILE_VARIABLE = "VELOCITY_ALLOWLIST_FILE";
    static final String READY_FILE_VARIABLE = "VELOCITY_ALLOWLIST_READY_FILE";
    static final String DEFAULT_FILE = "/var/lib/velocity/whitelist.json";
    static final String KICK_MESSAGE = "You are not whitelisted on this server.";

    private final Logger logger;
    private final Allowlist allowlist;

    @Inject
    public VelocityAllowlistPlugin(Logger logger) {
        this(logger, Path.of(System.getenv().getOrDefault(FILE_VARIABLE, DEFAULT_FILE)));
    }

    VelocityAllowlistPlugin(Logger logger, Path file) {
        this.logger = logger;
        this.allowlist = new Allowlist(file, logger::info, logger::warn);
    }

    @Subscribe
    public void onProxyInitialize(ProxyInitializeEvent event) {
        allowlist.refresh();
        String readyFile = System.getenv(READY_FILE_VARIABLE);
        if (readyFile != null && !readyFile.isEmpty()) {
            try {
                Files.writeString(Path.of(readyFile), "ok\n");
            } catch (IOException e) {
                logger.error("Failed to write allowlist readiness stamp {}", readyFile, e);
            }
        }
    }

    @Subscribe
    public void onLogin(LoginEvent event) {
        Player player = event.getPlayer();
        boolean allowed = false;
        try {
            allowed = allowlist.allows(player.getUniqueId());
        } catch (Throwable e) {
            logger.error("Allowlist check failed, denying login", e);
        }
        if (!allowed) {
            logger.info("Denied login for {} ({})", player.getUsername(), player.getUniqueId());
            event.setResult(ComponentResult.denied(Component.text(KICK_MESSAGE)));
        }
    }
}
