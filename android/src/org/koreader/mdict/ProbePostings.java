package org.koreader.mdict;

import java.io.ByteArrayOutputStream;
import java.io.DataInputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.IOException;
import java.io.UnsupportedEncodingException;
import java.net.URLDecoder;
import java.nio.charset.StandardCharsets;

/** Selects rows from the compact Monokakido publisher posting format. */
final class ProbePostings {
    private static final byte[] OPEN = "monokakidoSearch.put([".getBytes(StandardCharsets.US_ASCII);
    private static final byte[] CLOSE = "]);".getBytes(StandardCharsets.US_ASCII);
    private static final byte[] LEMMA_OPEN = "monokakidoSearch.put({".getBytes(StandardCharsets.US_ASCII);
    private static final byte[] LEMMA_CLOSE = "});".getBytes(StandardCharsets.US_ASCII);
    private static final int MIN_BYTES = 32 * 1024;
    private static final int MAX_BYTES = 8 * 1024 * 1024;
    private static final int MAX_QUERY_LENGTH = 4096;
    private static final String EQUALS = "equals=";

    /** A null result asks the caller to serve the original index. */
    static byte[] read(File file, String query) {
        return read(file, query, false);
    }

    static byte[] readLemmas(File file, String query) {
        return read(file, query, true);
    }

    private static byte[] read(File file, String query, boolean lemmas) {
        long size = file.length();
        if (size < MIN_BYTES || size > MAX_BYTES || query == null || query.length() > MAX_QUERY_LENGTH) return null;
        try {
            byte[][] keys = requestKeys(query);
            if (keys == null) return null;
            try (DataInputStream stream = new DataInputStream(new FileInputStream(file))) {
                byte[] bytes = new byte[(int) size];
                stream.readFully(bytes);
                if (stream.read() != -1) return null;
                return lemmas ? selectLemmas(bytes, keys) : select(bytes, keys);
            }
        } catch (IOException | IllegalArgumentException e) {
            return null;
        }
    }

    // A compact lemma shard is an object from inflected spellings to base forms.
    // Scan the UTF-8 bytes and send only the requested members to Chromium.
    // An escaped key or a different format must go through the regular JSON parser.
    private static byte[] selectLemmas(byte[] bytes, byte[][] keys) {
        int end = contentsEnd(bytes, LEMMA_OPEN, LEMMA_CLOSE);
        if (end < 0) return null;
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        out.write(LEMMA_OPEN, 0, LEMMA_OPEN.length);
        int pos = LEMMA_OPEN.length;
        while (pos < end) {
            int member = pos;
            int keyEnd = quoted(bytes, pos, end, false);
            if (keyEnd < 0 || keyEnd + 1 >= end || bytes[keyEnd + 1] != ':') return null;
            int valueEnd = quoted(bytes, keyEnd + 2, end, true);
            if (valueEnd < 0) return null;
            pos = valueEnd + 1;
            if (matchesKey(bytes, member + 1, keyEnd - member - 1, keys)) {
                if (out.size() > LEMMA_OPEN.length) out.write(',');
                out.write(bytes, member, pos - member);
            }
            if (pos == end) break;
            if (bytes[pos++] != ',' || pos == end) return null;
        }
        out.write(LEMMA_CLOSE, 0, LEMMA_CLOSE.length);
        return out.toByteArray();
    }

    private static byte[][] requestKeys(String query) throws UnsupportedEncodingException {
        // Split before decoding so an encoded "&" remains part of the term.
        String[] fields = query.split("&", -1);
        byte[][] keys = new byte[fields.length][];
        for (int i = 0; i < fields.length; i++) {
            String field = fields[i];
            if (!field.startsWith(EQUALS)) return null;
            String term = URLDecoder.decode(field.substring(EQUALS.length()), StandardCharsets.UTF_8.name());
            if (term.isEmpty() || term.length() > 256 || term.indexOf('\uFFFD') >= 0) return null;
            keys[i] = term.getBytes(StandardCharsets.UTF_8);
        }
        return keys;
    }

    // The known compact format has [key, integer postings, optional original
    // spelling] rows. Validate the whole shard, even if it has a matching row.
    // Other layouts, including JSON-escaped keys, use the regular browser parser.
    static byte[] select(byte[] bytes, byte[]... keys) {
        int end = contentsEnd(bytes, OPEN, CLOSE);
        if (end < 0) return null;

        ByteArrayOutputStream out = new ByteArrayOutputStream();
        out.write(OPEN, 0, OPEN.length);
        int pos = OPEN.length;
        while (pos < end) {
            int row = pos;
            if (bytes[pos++] != '[') return null;
            int keyStart = pos + 1;
            int keyEnd = quoted(bytes, pos, end, false);
            if (keyEnd < 0 || keyEnd + 1 >= end || bytes[keyEnd + 1] != ',') return null;
            boolean include = matchesKey(bytes, keyStart, keyEnd - keyStart, keys);
            pos = postings(bytes, keyEnd + 2, end);
            if (pos < 0 || pos >= end) return null;
            if (bytes[pos] == ',') {
                pos = quoted(bytes, pos + 1, end, true);
                if (pos < 0 || ++pos >= end) return null;
            }
            if (bytes[pos++] != ']') return null;
            if (include) {
                if (out.size() > OPEN.length) out.write(',');
                out.write(bytes, row, pos - row);
            }
            if (pos == end) break;
            if (bytes[pos++] != ',' || pos == end) return null;
        }
        out.write(CLOSE, 0, CLOSE.length);
        return out.toByteArray();
    }

    private static int contentsEnd(byte[] bytes, byte[] open, byte[] close) {
        int last = bytes.length;
        while (last > 0 && whitespace(bytes[last - 1])) last--;
        int end = last - close.length;
        return end >= open.length && matches(bytes, 0, open) && matches(bytes, end, close) ? end : -1;
    }

    private static int quoted(byte[] bytes, int pos, int end, boolean escapes) {
        if (pos >= end || bytes[pos++] != '"') return -1;
        while (pos < end) {
            int ch = bytes[pos++] & 255;
            if (ch == '"') return pos - 1;
            if (ch < 32) return -1;
            if (ch == '\\') {
                if (!escapes || pos >= end) return -1;
                ch = bytes[pos++];
                if (ch == 'u') {
                    if (pos + 4 > end) return -1;
                    for (int i = 0; i < 4; i++) {
                        int hex = bytes[pos++];
                        if (!digit(hex) && !(hex >= 'a' && hex <= 'f') && !(hex >= 'A' && hex <= 'F')) return -1;
                    }
                } else if (ch != '"' && ch != '\\' && ch != '/' && ch != 'b' && ch != 'f'
                        && ch != 'n' && ch != 'r' && ch != 't') {
                    return -1;
                }
            }
        }
        return -1;
    }

    private static int postings(byte[] bytes, int pos, int end) {
        if (pos >= end || bytes[pos++] != '[' || pos >= end) return -1;
        if (bytes[pos] == ']') return pos + 1;
        while (pos < end) {
            int first = bytes[pos++];
            if (!digit(first)) return -1;
            if (first != '0') {
                while (pos < end && digit(bytes[pos])) pos++;
            }
            if (pos >= end) return -1;
            int delimiter = bytes[pos++];
            if (delimiter == ']') return pos;
            if (delimiter != ',') return -1;
        }
        return -1;
    }

    private static boolean matches(byte[] bytes, int pos, byte[] expected) {
        for (byte value : expected) {
            if (bytes[pos++] != value) return false;
        }
        return true;
    }

    private static boolean matchesKey(byte[] bytes, int pos, int length, byte[][] keys) {
        for (byte[] key : keys) {
            if (length == key.length && matches(bytes, pos, key)) return true;
        }
        return false;
    }

    private static boolean whitespace(int ch) {
        return ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n';
    }

    private static boolean digit(int ch) {
        return ch >= '0' && ch <= '9';
    }

    private ProbePostings() {}
}
