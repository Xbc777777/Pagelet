package android.text;

import org.jsoup.Jsoup;
import org.jsoup.nodes.Element;
import org.jsoup.nodes.Node;
import org.jsoup.nodes.TextNode;
import org.jsoup.select.NodeTraversor;
import org.jsoup.select.NodeVisitor;

/** Android Html.fromHtml adapter backed directly by Jsoup DOM NodeTraversor (zero sentinel/regex hacks). */
public final class Html {
    public static final int FROM_HTML_MODE_LEGACY = 0;
    public static final int FROM_HTML_MODE_COMPACT = 63;
    public static final int FROM_HTML_SEPARATOR_LINE_BREAK_PARAGRAPH = 0x00000001;
    public static final int FROM_HTML_SEPARATOR_LINE_BREAK_HEADING = 0x00000002;
    public static final int FROM_HTML_SEPARATOR_LINE_BREAK_LIST_ITEM = 0x00000004;
    public static final int FROM_HTML_SEPARATOR_LINE_BREAK_LIST = 0x00000008;
    public static final int FROM_HTML_SEPARATOR_LINE_BREAK_DIV = 0x00000010;
    public static final int FROM_HTML_SEPARATOR_LINE_BREAK_BLOCKQUOTE = 0x00000020;
    public static final int FROM_HTML_OPTION_USE_CSS_COLORS = 0x00000100;

    private Html() {}

    public static Spanned fromHtml(String source) { return fromHtml(source, FROM_HTML_MODE_LEGACY); }

    public static Spanned fromHtml(String source, int flags) {
        if (source == null || source.isEmpty()) return new SpannableString("");
        Element body = Jsoup.parse(source).body();
        StringBuilder sb = new StringBuilder(source.length());
        NodeTraversor.traverse(new NodeVisitor() {
            int ignoredDepth, preDepth, pendingNewlines;
            boolean hasContent, trailingSpace;

            @Override public void head(Node node, int depth) {
                if (node instanceof Element) {
                    String tag = ((Element) node).normalName();
                    if (isIgnored(tag)) { ignoredDepth++; return; }
                    if (ignoredDepth > 0) return;
                    if ("br".equals(tag)) { flushBlock(); sb.append('\n'); hasContent = true; trailingSpace = false; return; }
                    if ("pre".equals(tag)) { if (hasContent) pendingNewlines = Math.max(pendingNewlines, 1); preDepth++; return; }
                    int sep = blockSep(tag, flags);
                    if (sep > 0 && hasContent) pendingNewlines = Math.max(pendingNewlines, sep);
                } else if (node instanceof TextNode && ignoredDepth == 0) {
                    String raw = ((TextNode) node).getWholeText();
                    if (raw.isEmpty()) return;
                    if (preDepth > 0) { flushBlock(); sb.append(raw); hasContent = true; trailingSpace = false; return; }
                    for (int i = 0, len = raw.length(); i < len; ) {
                        if (isWs(raw.charAt(i))) {
                            while (i < len && isWs(raw.charAt(i))) i++;
                            if (hasContent && pendingNewlines == 0 && !trailingSpace && sb.length() > 0 && sb.charAt(sb.length() - 1) != '\n') {
                                sb.append(' '); trailingSpace = true;
                            }
                        } else {
                            flushBlock();
                            int s = i;
                            while (i < len && !isWs(raw.charAt(i))) i++;
                            sb.append(raw, s, i); hasContent = true; trailingSpace = false;
                        }
                    }
                }
            }

            @Override public void tail(Node node, int depth) {
                if (!(node instanceof Element)) return;
                String tag = ((Element) node).normalName();
                if (isIgnored(tag)) { if (ignoredDepth > 0) ignoredDepth--; return; }
                if (ignoredDepth > 0) return;
                if ("pre".equals(tag)) { if (preDepth > 0) preDepth--; if (hasContent) pendingNewlines = Math.max(pendingNewlines, 1); return; }
                int sep = blockSep(tag, flags);
                if (sep > 0 && hasContent) pendingNewlines = Math.max(pendingNewlines, sep);
            }

            private void flushBlock() {
                if (pendingNewlines <= 0 || !hasContent) return;
                if (trailingSpace && sb.length() > 0 && sb.charAt(sb.length() - 1) == ' ') sb.setLength(sb.length() - 1);
                sb.append(pendingNewlines >= 2 ? "\n\n" : "\n");
                pendingNewlines = 0; trailingSpace = false;
            }
        }, body);
        if (sb.length() > 0 && sb.charAt(sb.length() - 1) == ' ' && body.selectFirst("pre") == null) sb.setLength(sb.length() - 1);
        return new SpannableString(sb.toString());
    }

    private static boolean isIgnored(String tag) {
        return "script".equals(tag) || "style".equals(tag) || "head".equals(tag) || "title".equals(tag);
    }

    private static boolean isWs(char c) { return c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\f'; }

    private static int blockSep(String tag, int flags) {
        switch (tag) {
            case "p": return (flags & FROM_HTML_SEPARATOR_LINE_BREAK_PARAGRAPH) != 0 ? 1 : 2;
            case "h1": case "h2": case "h3": case "h4": case "h5": case "h6":
                return (flags & FROM_HTML_SEPARATOR_LINE_BREAK_HEADING) != 0 ? 1 : 2;
            case "li": return (flags & FROM_HTML_SEPARATOR_LINE_BREAK_LIST_ITEM) != 0 ? 1 : 2;
            case "ul": case "ol": return (flags & FROM_HTML_SEPARATOR_LINE_BREAK_LIST) != 0 ? 1 : 2;
            case "div": return (flags & FROM_HTML_SEPARATOR_LINE_BREAK_DIV) != 0 ? 1 : 2;
            case "blockquote": return (flags & FROM_HTML_SEPARATOR_LINE_BREAK_BLOCKQUOTE) != 0 ? 1 : 2;
            case "tr": return 1;
            default: return 0;
        }
    }

    public static String toHtml(Spanned text) { return text == null ? "" : "<p>" + escapeHtml(text).replace("\n", "<br>") + "</p>"; }
    public static String escapeHtml(CharSequence text) { return text == null ? "" : TextUtils.htmlEncode(text.toString()); }
}
