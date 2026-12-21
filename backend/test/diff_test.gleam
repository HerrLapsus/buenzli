import buenzli/diff.{Added, Context, DiffLine, Removed}
import buenzli/review
import gleam/bit_array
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

pub fn parse_handles_crlf_renames_empty_context_and_post_hunk_footer_test() {
  let raw =
    "diff --git a/old.gleam b/new.gleam\r\nrename from old.gleam\r\nrename to new.gleam\r\n@@ -1,3 +1,3 @@\r\n-old\r\n\r\n+new\r\n end\r\n-- \r\n2.45.0\r\n"
  let assert [file] = diff.parse(raw)
  assert file.path == "new.gleam"
  assert file.previous_path == Some("old.gleam")
  let assert [hunk] = file.hunks
  assert list.length(hunk.lines) == 4
  let assert [_, blank, added, last] = hunk.lines
  assert blank == DiffLine(Context, Some(2), Some(1), "")
  assert added == DiffLine(Added, None, Some(2), "new")
  assert last == DiffLine(Context, Some(3), Some(3), "end")
}

pub fn parse_handles_quoted_paths_and_embedded_b_slash_test() {
  let raw =
    "diff --git a/dir b/file.gleam b/dir b/file.gleam\n--- a/dir b/file.gleam\n+++ b/dir b/file.gleam\n@@ -1 +1 @@\n-a\n+b\ndiff --git \"a/src/café.gleam\" \"b/src/café.gleam\"\n--- \"a/src/café.gleam\"\n+++ \"b/src/café.gleam\"\n@@ -1 +1 @@\n-x\n+y\n"
  let assert [first, second] = diff.parse(raw)
  assert first.path == "dir b/file.gleam"
  assert first.previous_path == None
  assert second.path == "src/café.gleam"
  assert second.previous_path == None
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
  assert !string.contains(rendered, "+  }")
  assert !string.contains(rendered, " }")
}

pub fn extract_snippet_handles_pure_deletions_and_deleted_files_test() {
  let raw =
    "diff --git a/src/del.gleam b/src/del.gleam\n--- a/src/del.gleam\n+++ b/src/del.gleam\n@@ -10,2 +9,0 @@\n-removed1\n-removed2\ndiff --git a/src/gone.gleam b/src/gone.gleam\ndeleted file mode 100644\n--- a/src/gone.gleam\n+++ /dev/null\n@@ -1,3 +0,0 @@\n-line1\n-line2\n-line3\n"
  let files = diff.parse(raw)
  let assert Some(pure_del) =
    diff.extract_snippet(
      files,
      review.normalize_location("src/del.gleam", 10, 10),
      0,
    )
  assert list.length(pure_del.lines) == 2

  let assert Some(deleted_file) =
    diff.extract_snippet(
      files,
      review.normalize_location("src/gone.gleam", 2, 2),
      0,
    )
  assert deleted_file.lines == [DiffLine(Removed, Some(2), None, "line2")]
}

pub fn extract_snippet_returns_none_for_missing_file_test() {
  let files = diff.parse(sample_unified_diff)
  let loc = review.normalize_location("src/missing.gleam", 1, 2)
  assert diff.extract_snippet(files, loc, 2) == None
}

pub fn format_excerpt_strictly_enforces_byte_budget_test() {
  let files = diff.parse(sample_unified_diff)
  let excerpt = diff.format_excerpt(files, 80)
  assert string.contains(excerpt, "truncated to byte budget")
  assert bit_array.byte_size(bit_array.from_string(excerpt)) <= 80
  assert diff.format_excerpt(files, 0) == ""
}
