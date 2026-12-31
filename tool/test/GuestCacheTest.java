package com.github.unidbg.linux.android.dvm;

import java.nio.file.Files;
import java.nio.file.Path;

public final class GuestCacheTest {
    private static final String PREFIX = "/data/data/com.winbox/cache";

    private static void reject(String suffix) {
        try {
            GuestCache.map(PREFIX + suffix);
            throw new AssertionError("Accepted invalid suffix: " + suffix);
        } catch (IllegalArgumentException expected) {}
    }

    public static void main(String[] args) throws Exception {
        assert GuestCache.map(null) == null;
        assert GuestCache.map(PREFIX + "2").equals(PREFIX + "2");
        assert GuestCache.map("/tmp/foo").equals("/tmp/foo");
        if (args.length == 0) {
            assert GuestCache.map(PREFIX).equals(PREFIX);
            return;
        }
        Path parent = Path.of(args[0]);
        Path root = Path.of(GuestCache.map(PREFIX));
        assert root.getParent().equals(parent);
        assert GuestCache.map(PREFIX + "/").endsWith("/");
        Path file = Path.of(GuestCache.map(PREFIX + "/code_cache/sharedb/a"));
        assert file.startsWith(root);
        Files.writeString(file, "fixture");
        assert Files.readString(Path.of(GuestCache.map(PREFIX + "//code_cache/./sharedb/a"))).equals("fixture");
        reject("/../escape");
        reject("/code_cache/../../escape");
        reject("/a\\b");
        reject("/a\0b");
        Files.createSymbolicLink(root.resolve("link"), parent);
        reject("/link/outside");
        System.out.println(root);
    }
}
