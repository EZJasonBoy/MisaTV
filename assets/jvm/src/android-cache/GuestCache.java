package com.github.unidbg.linux.android.dvm;

import java.io.IOException;
import java.io.UncheckedIOException;
import java.nio.file.Files;
import java.nio.file.LinkOption;
import java.nio.file.Path;
import java.util.Comparator;

/** One disposable directory per spider JVM, only for the emulated cache prefix. */
final class GuestCache {
    private static final String PREFIX = "/data/data/com.winbox/cache";
    private static final String PARENT = System.getProperty("misatv.androidCache");
    private static Path root;

    private GuestCache() {}

    private static synchronized Path cacheRoot() throws IOException {
        if (root == null) {
            Path parent = Path.of(PARENT);
            if (!parent.isAbsolute() || !Files.isDirectory(parent, LinkOption.NOFOLLOW_LINKS)) {
                throw new IOException("Invalid Android cache parent");
            }
            Path owned = Files.createTempDirectory(parent, "misatv-android-cache-");
            Runtime.getRuntime().addShutdownHook(new Thread(() -> cleanup(owned), "MisaCacheCleanup"));
            Files.createDirectories(owned.resolve("code_cache/sharedb"));
            root = owned;
        }
        return root;
    }

    private static void cleanup(Path owned) {
        // Files.walk does not follow symlinks. Never remove the parent directory.
        try (var paths = Files.walk(owned)) {
            paths.sorted(Comparator.reverseOrder()).forEach(file -> {
                try {
                    Files.deleteIfExists(file);
                } catch (IOException ignored) {}
            });
        } catch (IOException | UncheckedIOException ignored) {}
    }

    static String map(String value) {
        if (PARENT == null || value == null ||
                !(value.equals(PREFIX) || value.startsWith(PREFIX + "/"))) {
            return value;
        }
        String suffix = value.substring(PREFIX.length());
        if (suffix.indexOf(0) >= 0 || suffix.indexOf('\\') >= 0) {
            throw new IllegalArgumentException("Invalid cache path");
        }
        try {
            Path local = cacheRoot();
            if (Files.isSymbolicLink(local)) throw new IllegalArgumentException("Cache root link");
            for (String part : suffix.split("/")) {
                if (part.isEmpty() || part.equals(".")) continue;
                if (part.equals("..")) throw new IllegalArgumentException("Invalid cache path");
                local = local.resolve(part);
                if (Files.isSymbolicLink(local)) throw new IllegalArgumentException("Cache link");
            }
            return local.toString() + (value.endsWith("/") ? "/" : "");
        } catch (IOException e) {
            throw new UncheckedIOException(e);
        }
    }
}
