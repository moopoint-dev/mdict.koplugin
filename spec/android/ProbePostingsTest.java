package org.koreader.mdict;

import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.Arrays;

final class ProbePostingsTest {
    private static byte[] member(String rows) {
        return ("monokakidoSearch.put([" + rows + "]);\n").getBytes(StandardCharsets.UTF_8);
    }

    private static void expectRows(byte[] result, String expected) {
        byte[] wanted = Arrays.copyOf(member(expected), member(expected).length - 1);
        if (!Arrays.equals(result, wanted)) throw new AssertionError("Wrong posting rows for " + expected);
    }

    private static void selects(String rows, String key, String expected) {
        expectRows(ProbePostings.select(member(rows), key.getBytes(StandardCharsets.UTF_8)), expected);
    }

    private static void usesFullShard(String rows) {
        byte[] result = ProbePostings.select(member(rows), "the".getBytes(StandardCharsets.UTF_8));
        if (result != null) throw new AssertionError("Unsupported shard was filtered");
    }

    private static void readsGroupedTerms() throws Exception {
        String accent = "[\"café & +%\",[1,2,7]]";
        String ideograph = "[\"𠮷\",[3,4,7]]";
        StringBuilder rows = new StringBuilder("[\"other\",[");
        for (int i = 0; i < 17000; i++) rows.append("1,");
        rows.append("1]],").append(accent).append(',').append(ideograph);
        Path index = Files.createTempFile("mdict-postings", ".js");
        try {
            Files.write(index, member(rows.toString()));
            byte[] result = ProbePostings.read(index.toFile(),
                    "equals=%F0%A0%AE%B7&equals=caf%C3%A9%20%26%20%2B%25&equals=missing");
            expectRows(result, accent + "," + ideograph);
            expectRows(ProbePostings.read(index.toFile(), "equals=missing"), "");
            if (ProbePostings.read(index.toFile(), "equals=caf%C3%A9&other=%26") != null
                    || ProbePostings.read(index.toFile(), "equals=%zz") != null) {
                throw new AssertionError("Invalid posting request was filtered");
            }
        } finally {
            Files.delete(index);
        }
    }

    private static void readsOnlyRequestedLemmas() throws Exception {
        StringBuilder entries = new StringBuilder("monokakidoSearch.put({");
        for (int i = 0; i < 3000; i++) entries.append("\"entry").append(i).append("\":\"lemma\",");
        entries.append("\"café\":\"cafe\",\"don’t\":\"do\",\"𠮷\":\"吉\",\"é\":\"e\"});\n");
        Path file = Files.createTempFile("mdict-lemmas", ".js");
        try {
            Files.write(file, entries.toString().getBytes(StandardCharsets.UTF_8));
            byte[] chosen = ProbePostings.readLemmas(file.toFile(), "equals=caf%C3%A9&equals=%F0%A0%AE%B7&equals=missing");
            String result = new String(chosen, StandardCharsets.UTF_8);
            String expected = "monokakidoSearch.put({\"café\":\"cafe\",\"𠮷\":\"吉\"});";
            if (!result.equals(expected)) throw new AssertionError("Wrong lemma entries: " + result);
            result = new String(ProbePostings.readLemmas(file.toFile(), "equals=missing"), StandardCharsets.UTF_8);
            if (!result.equals("monokakidoSearch.put({});")) throw new AssertionError("Unexpected lemma: " + result);
            if (ProbePostings.readLemmas(file.toFile(), "equals=%zz") != null) throw new AssertionError("Invalid lemma query");
            Files.write(file, entries.toString().replace("\"é\":\"e\"", "\"\\u00e9\":\"e\"")
                    .getBytes(StandardCharsets.UTF_8));
            if (ProbePostings.readLemmas(file.toFile(), "equals=missing") != null) {
                throw new AssertionError("Escaped keys must use the original file");
            }
        } finally {
            Files.delete(file);
        }
    }

    public static void main(String[] args) throws Exception {
        String first = "[\"the\",[1,12,7],\"The \\\"word\\\"\"]";
        String second = "[\"the\",[2,13,1]]";
        String rows = first + ",[\"there\",[3,0,7]]," + second + ",[\"𠮷\",[4294967295,8,7]]";
        selects(rows, "the", first + "," + second);
        selects(rows, "𠮷", "[\"𠮷\",[4294967295,8,7]]");
        selects(rows, "th", "");
        selects("", "the", "");
        usesFullShard("[\"\\u0074he\",[1,2,7]]");
        usesFullShard("[\"the\",[1,02,7]]");
        usesFullShard(first + ",[\"other\",[true,7,1]]");
        usesFullShard(first + ",[\"other\",[1,7,1],\"\\u01zz\"]");
        usesFullShard(first + ",");
        readsGroupedTerms();
        readsOnlyRequestedLemmas();
    }
}
