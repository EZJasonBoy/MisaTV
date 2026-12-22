package com.kniephos.kniephos

import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.io.IOException

class TvBackupDownloadsTest {
    @get:Rule val temp = TemporaryFolder()
    private val name = "misatv-backup-20261222-120000.json"

    @Test
    fun legacyExportCreatesDirectoryAndKeepsExistingFiles() {
        val dir = File(temp.root, "Download/MisaTV")
        val first = writeNewBackup(dir, name, "第一次备份")
        val second = writeNewBackup(dir, name, "第二次备份")
        assertEquals(File(dir, name), first)
        assertEquals("misatv-backup-20261222-120000 (1).json", second.name)
        assertEquals("第一次备份", first.readText())
        assertEquals("第二次备份", second.readText())
    }

    @Test
    fun legacyExportReportsUnavailableDirectory() {
        val blocked = temp.newFile("MisaTV")
        assertThrows(IOException::class.java) { writeNewBackup(blocked, name, "新备份") }
        assertEquals(0L, blocked.length())
    }
}
