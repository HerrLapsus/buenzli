import buenzli/diff.{Added, Context, DiffLine, Removed}
import buenzli/review
import gleam/list
import gleam/option.{None, Some}
import gleam/string

const sample_unified_diff =
  "diff --git a/src/auth.gleam b/src/auth.gleam
index 1111111..2222222 100644
--- a/src/auth.gleam
+++ b/src/auth.gleam
@@ -10,4 +10,5 @@ pub fn check(token) {
   let trimmed = string.trim(token)
-  trimmed != \"\"
+  case trimmed == \"\" {
+    True -> Error(Nil)
+    False -> Ok(trimmed)
+  }
 }
diff --git a/assets/logo.png b/assets/logo.png
new file mode 100644
Binary files /dev/null and b/assets/logo.png differ
"

pub fn parse_unified_diff_tracks_line_numbers_and_binary_files_test() {
  let files = diff.parse(sample_unified_diff)
  assert list.length(files) == 2

  let assert [auth, logo] = files
  assert auth.path == "src/auth.gleam"
  assert auth.is_binary == False
  assert list.length(auth.hunks) == 1

  let assert [hunk] = auth.hunks
  assert hunk.old_start == 10
  assert hunk.new_start == 10
  assert list.length(hunk.lines) == 7

  let assert [first, second, third, ..] = hunk.lines
  assert first
    == DiffLine(
      Context,
      Some(10),
      Some(10),
      "  let trimmed = string.trim(token)",
    )
  assert second == DiffLine(Removed, Some(11), None, "  trimmed != \"\"")
  assert third == DiffLine(Added, None, Some(11), "  case trimmed == \"\" {")

  assert logo.path == "assets/logo.png"
  assert logo.is_new == True
  assert logo.is_binary == True
}

pub fn parse_handles_crlf_and_renames_test() {
  let crlf =
    "diff --git a/old.gleam b/new.gleam\r\nrename from old.gleam\r\nrename to new.gleam\r\n@@ -1 +1 @@\r\n-old\r\n+new\r\n"
  let assert [file] = diff.parse(crlf)
  assert file.path == "new.gleam"
  assert file.previous_path == Some("old.gleam")
  let assert [hunk] = file.hunks
  assert hunk.old_count == 1
  assert hunk.new_count == 1
}

pub fn extract_snippet_returns_only_targeted_window_test() {
  let files = diff.parse(sample_unified_diff)
  let loc = review.normalize_location("src\\auth.gleam", 11, 12)
  let assert Some(snippet) = diff.extract_snippet(files, loc, 1)

  assert snippet.path == "src/auth.gleam"
  assert snippet.start_line == 11
  assert snippet.end_line == 12
  let rendered = diff.format_snippet(snippet)
  assert string.contains(rendered, "### src/auth.gleam:11-12")
  assert string.contains(rendered, "+  case trimmed == \"\" {")
  assert !string.contains(rendered, "assets/logo.png")
}

pub fn extract_snippet_returns_none_for_missing_file_test() {
  let files = diff.parse(sample_unified_diff)
  let loc = review.normalize_location("src/missing.gleam", 1, 2)
  assert diff.extract_snippet(files, loc, 2) == None
}

pub fn format_excerpt_enforces_byte_budget_test() {
  let files = diff.parse(sample_unified_diff)
  let excerpt = diff.format_excerpt(files, 80)
  assert string.contains(excerpt, "truncated to byte budget")
}
