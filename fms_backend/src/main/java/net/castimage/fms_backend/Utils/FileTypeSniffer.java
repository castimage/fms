package net.castimage.fms_backend.Utils;

import java.io.IOException;
import java.io.InputStream;
import java.nio.ByteBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.CodingErrorAction;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Arrays;
import java.util.Locale;
import java.util.Set;

/**
 * 附件类型嗅探。上传扩展名仅是候选，落盘后按文件头复核并返回服务端确定的 MIME；
 * 文本类按严格 UTF-8 且拒绝 NUL 校验，所有下载一律由控制器强制 attachment。
 */
public final class FileTypeSniffer {

    private static final Set<String> TEXT_EXTENSIONS = Set.of("csv", "txt", "tsv");
    private static final Set<String> PUBLIC_IMAGE_EXTENSIONS = Set.of("jpg", "jpeg", "png", "gif");
    private static final byte[] OLE = {(byte) 0xD0, (byte) 0xCF, 0x11, (byte) 0xE0,
            (byte) 0xA1, (byte) 0xB1, 0x1A, (byte) 0xE1};
    private static final byte[] PNG = {(byte) 0x89, 0x50, 0x4E, 0x47,
            0x0D, 0x0A, 0x1A, 0x0A};

    private FileTypeSniffer() {
    }

    /**
     * 按扩展名和文件头返回规范 MIME，扩展名与内容不符、编码非法或未知类型返回 null。
     */
    public static String detect(Path path, String extension) throws IOException {
        String ext = extension == null ? "" : extension.toLowerCase(Locale.ROOT);
        if (TEXT_EXTENSIONS.contains(ext)) {
            return isPlainText(path) ? MediaTypes.TEXT_PLAIN : null;
        }
        byte[] head;
        try (InputStream in = Files.newInputStream(path)) {
            head = in.readNBytes(16);
        }
        return switch (ext) {
            case "pdf" -> startsWith(head, "%PDF-".getBytes(StandardCharsets.US_ASCII))
                    ? MediaTypes.APPLICATION_PDF : null;
            case "jpg", "jpeg" -> hasJpegSignature(head) ? MediaTypes.IMAGE_JPEG : null;
            case "png" -> startsWith(head, PNG) ? MediaTypes.IMAGE_PNG : null;
            case "gif" -> startsWith(head, "GIF87a".getBytes(StandardCharsets.US_ASCII))
                    || startsWith(head, "GIF89a".getBytes(StandardCharsets.US_ASCII))
                    ? MediaTypes.IMAGE_GIF : null;
            case "doc" -> startsWith(head, OLE) ? MediaTypes.APPLICATION_MSWORD : null;
            case "xls" -> startsWith(head, OLE) ? MediaTypes.APPLICATION_MS_EXCEL : null;
            case "docx" -> isZip(head) ? MediaTypes.DOCX : null;
            case "xlsx" -> isZip(head) ? MediaTypes.XLSX : null;
            default -> null;
        };
    }

    /**
     * 仅登录页背景可匿名公开，且必须同时通过扩展名白名单和内容嗅探。
     */
    public static boolean isPublicImage(String extension) {
        return extension != null && PUBLIC_IMAGE_EXTENSIONS.contains(extension.toLowerCase(Locale.ROOT));
    }

    private static boolean startsWith(byte[] bytes, byte[] prefix) {
        return bytes.length >= prefix.length
                && Arrays.equals(Arrays.copyOf(bytes, prefix.length), prefix);
    }

    private static boolean hasJpegSignature(byte[] bytes) {
        return bytes.length >= 3 && (bytes[0] & 0xFF) == 0xFF
                && (bytes[1] & 0xFF) == 0xD8 && (bytes[2] & 0xFF) == 0xFF;
    }

    private static boolean isZip(byte[] bytes) {
        return bytes.length >= 4 && bytes[0] == 'P' && bytes[1] == 'K'
                && ((bytes[2] == 3 && bytes[3] == 4)
                || (bytes[2] == 5 && bytes[3] == 6)
                || (bytes[2] == 7 && bytes[3] == 8));
    }

    private static boolean isPlainText(Path path) {
        byte[] bytes;
        try {
            bytes = Files.readAllBytes(path);
        } catch (IOException e) {
            return false;
        }
        for (byte b : bytes) {
            int value = b & 0xFF;
            if (value == 0 || (value < 0x20 && value != '\n' && value != '\r' && value != '\t')) {
                return false;
            }
        }
        try {
            StandardCharsets.UTF_8.newDecoder()
                    .onMalformedInput(CodingErrorAction.REPORT)
                    .onUnmappableCharacter(CodingErrorAction.REPORT)
                    .decode(ByteBuffer.wrap(bytes));
            return true;
        } catch (CharacterCodingException e) {
            return false;
        }
    }

    private static final class MediaTypes {
        private static final String TEXT_PLAIN = "text/plain";
        private static final String APPLICATION_PDF = "application/pdf";
        private static final String IMAGE_JPEG = "image/jpeg";
        private static final String IMAGE_PNG = "image/png";
        private static final String IMAGE_GIF = "image/gif";
        private static final String APPLICATION_MSWORD = "application/msword";
        private static final String APPLICATION_MS_EXCEL = "application/vnd.ms-excel";
        private static final String DOCX = "application/vnd.openxmlformats-officedocument.wordprocessingml.document";
        private static final String XLSX = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet";
    }
}
