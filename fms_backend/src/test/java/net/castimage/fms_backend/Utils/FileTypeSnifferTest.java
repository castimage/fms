package net.castimage.fms_backend.Utils;

import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;

import static org.junit.jupiter.api.Assertions.assertEquals;
import static org.junit.jupiter.api.Assertions.assertFalse;
import static org.junit.jupiter.api.Assertions.assertNull;
import static org.junit.jupiter.api.Assertions.assertTrue;

/**
 * 附件类型嗅探测试，扩展名仅是候选，内容头不符拒绝，文本拒绝 NUL 和非 UTF-8。
 */
class FileTypeSnifferTest {

    @TempDir
    Path dir;

    private Path put(String name, byte[] bytes) throws Exception {
        Path path = dir.resolve(name);
        Files.write(path, bytes);
        return path;
    }

    @Test
    void recognisesAllowedBinarySignatures() throws Exception {
        byte[] ole = {(byte) 0xD0, (byte) 0xCF, 0x11, (byte) 0xE0,
                (byte) 0xA1, (byte) 0xB1, 0x1A, (byte) 0xE1, 0, 0};
        byte[] zip = {'P', 'K', 3, 4, 0, 0, 0, 0};
        assertEquals("application/pdf", FileTypeSniffer.detect(put("a.pdf", "%PDF-1.7".getBytes()), "pdf"));
        assertEquals("image/jpeg", FileTypeSniffer.detect(put("a.jpg", new byte[]{(byte) 0xFF, (byte) 0xD8, (byte) 0xFF, 0}), "jpg"));
        assertEquals("image/png", FileTypeSniffer.detect(put("a.png", new byte[]{(byte) 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A}), "png"));
        assertEquals("image/gif", FileTypeSniffer.detect(put("a.gif", "GIF89a".getBytes()), "gif"));
        assertEquals("application/msword", FileTypeSniffer.detect(put("a.doc", ole), "doc"));
        assertEquals("application/vnd.ms-excel", FileTypeSniffer.detect(put("a.xls", ole), "xls"));
        assertEquals("application/vnd.openxmlformats-officedocument.wordprocessingml.document",
                FileTypeSniffer.detect(put("a.docx", zip), "docx"));
        assertEquals("application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
                FileTypeSniffer.detect(put("a.xlsx", zip), "xlsx"));
    }

    @Test
    void rejectsExtensionAndContentMismatch() throws Exception {
        assertNull(FileTypeSniffer.detect(put("fake.jpg", "<html><script>alert(1)</script>".getBytes()), "jpg"));
        assertNull(FileTypeSniffer.detect(put("fake.pdf", "%PDF-1.7".getBytes()), "png"));
        assertNull(FileTypeSniffer.detect(put("fake.docx", "not zip".getBytes()), "docx"));
    }

    @Test
    void acceptsUtf8TextAndRejectsBinaryOrInvalidEncoding() throws Exception {
        assertEquals("text/plain", FileTypeSniffer.detect(put("a.csv", "科目,金额\n现金,10\n".getBytes(StandardCharsets.UTF_8)), "csv"));
        assertNull(FileTypeSniffer.detect(put("nul.txt", new byte[]{'a', 0, 'b'}), "txt"));
        assertNull(FileTypeSniffer.detect(put("bad.txt", new byte[]{(byte) 0xC3, 0x28}), "txt"));
    }

    @Test
    void publicBackgroundOnlyAllowsRasterImages() {
        assertTrue(FileTypeSniffer.isPublicImage("jpg"));
        assertTrue(FileTypeSniffer.isPublicImage("PNG"));
        assertFalse(FileTypeSniffer.isPublicImage("svg"));
        assertFalse(FileTypeSniffer.isPublicImage("pdf"));
        assertFalse(FileTypeSniffer.isPublicImage(null));
    }
}
