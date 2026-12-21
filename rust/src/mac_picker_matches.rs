//! Project Nucleo's chosen positions back onto the original display fields.
//! Search columns also contain invisible ancestors, commands and agent state.
//! Running a second search on just the title would highlight unrelated text.
use super::{Candidate, SearchField};
use nucleo::{Matcher, Nucleo};
use serde_json::{json, Value};
use unicode_segmentation::UnicodeSegmentation;

#[derive(Clone, Copy, Debug, Eq, PartialEq, Ord, PartialOrd)]
pub(super) enum Field {
    Title,
    Name,
    Detail,
    Path,
    Subtitle,
    Hidden,
}
use Field::*;

impl Field {
    fn key(self) -> &'static str {
        match self {
            Title => "title",
            Name => "name",
            Detail => "detail",
            Path => "path",
            Subtitle => "subtitle",
            Hidden => unreachable!(),
        }
    }
}

// Byte offsets are cheap to record at collection time. Only hits in the
// bounded result list need grapheme segmentation and UTF-16 conversion.
#[derive(Clone, Copy, Debug, PartialEq)]
struct Span {
    column: SearchField,
    field: Field,
    start: u32,
    len: u32,
    // A combined tab's detail can contain both a title and a command.
    destination: u32,
}

#[derive(Clone, Debug, Default, PartialEq)]
pub(super) struct Mapping(Vec<Span>);

impl Mapping {
    /// Preserve the order, spaces and empty fields of the indexed text.
    pub(super) fn join(&mut self, column: SearchField, parts: &[(Field, &str)]) -> String {
        let mut text = String::with_capacity(parts.iter().map(|(_, s)| s.len() + 1).sum());
        for (i, &(field, part)) in parts.iter().enumerate() {
            if i != 0 {
                text.push(' ');
            }
            if field != Hidden && !part.is_empty() {
                self.0.push(Span {
                    column,
                    field,
                    start: text.len() as u32,
                    len: part.len() as u32,
                    destination: 0,
                });
            }
            text.push_str(part);
        }
        text
    }

    // Local snapshot columns replace control characters with spaces.
    // A non-ASCII control shrinks by a byte, shifting every following span.
    pub(super) fn clean_column(&mut self, column: SearchField, text: &mut String) {
        if !text.contains(char::is_control) {
            return;
        }
        let cleaned = super::clean(text);
        if cleaned.len() != text.len() {
            for span in self.0.iter_mut().filter(|s| s.column == column) {
                let start = span.start as usize;
                let end = start + span.len as usize;
                span.start = super::clean(&text[..start]).len() as u32;
                span.len = super::clean(&text[start..end]).len() as u32;
            }
        }
        *text = cleaned;
    }

    /// The window keeps its identity. Its old command column is replaced,
    /// its other two columns are extended, and only the pane path survives
    /// if the pane supplies one. Never infer offsets by splitting on spaces.
    pub(super) fn combine(window: &mut Candidate, pane: &Candidate, detail: &[&str]) {
        let mut spans = std::mem::take(&mut window.mapping.0);
        let remap = |span: &mut Span, from_pane: bool| {
            let source: &Candidate = if from_pane { pane } else { window };
            let start = span.start as usize;
            let Some(text) = source
                .column(span.column)
                .get(start..start + span.len as usize)
            else {
                return false;
            };
            if from_pane && span.column != SearchField::Command {
                span.start += window.column(span.column).len() as u32 + 1;
            }
            if span.field == Path {
                return text == window.path
                    || (window.path.contains(char::is_control)
                        && text == super::clean(&window.path));
            }
            if text == window.title {
                span.field = Title;
                return true;
            }
            let mut offset = 0;
            for &part in detail {
                if text == part {
                    span.field = Detail;
                    span.destination = offset;
                    return true;
                }
                offset += (part.len() + " · ".len()) as u32;
            }
            false
        };
        spans.retain_mut(|span| span.column != SearchField::Command && remap(span, false));
        spans.extend(
            pane.mapping
                .0
                .iter()
                .copied()
                .filter_map(|mut span| remap(&mut span, true).then_some(span)),
        );
        window.mapping.0 = spans;
    }
}

impl Candidate {
    fn column(&self, field: SearchField) -> &str {
        match field {
            SearchField::All => &self.search,
            SearchField::Name => &self.name_search,
            SearchField::Command => &self.command_search,
            SearchField::Path => &self.path,
        }
    }
}

pub(super) struct Highlights<'a> {
    scorer: &'a mut Matcher,
    column: SearchField,
    indices: Vec<u32>,
    // Field, byte offset and end in the displayed field.
    hits: Vec<(Field, usize, usize)>,
}

impl<'a> Highlights<'a> {
    pub(super) fn new(scorer: &'a mut Matcher, column: SearchField) -> Self {
        Self {
            scorer,
            column,
            indices: Vec::new(),
            hits: Vec::new(),
        }
    }

    pub(super) fn apply(
        &mut self,
        index: usize,
        local_len: usize,
        matcher: &Nucleo<usize>,
        row: &Candidate,
        value: &mut Value,
    ) {
        let column = self.column;
        let snapshot = matcher.snapshot();
        // Each index is populated sequentially from a contiguous slice.
        let Some(item) = snapshot.get_item((index - local_len) as u32) else {
            return;
        };
        if *item.data != index {
            return;
        }
        let pattern = snapshot.pattern().column_pattern(column.column());
        let haystack = item.matcher_columns[column.column()].slice(..);
        self.indices.clear();
        if pattern
            .indices(haystack, self.scorer, &mut self.indices)
            .is_none()
            || self.indices.is_empty()
        {
            return;
        }
        // Positive atoms can overlap and need not be in query order.
        self.indices.sort_unstable();
        self.indices.dedup();
        self.hits.clear();
        let text = row.column(column);
        let mut hit = |start: usize, end: usize| {
            if column == SearchField::Path {
                self.hits.push((Path, start, end));
                return;
            }
            for span in &row.mapping.0 {
                let base = span.start as usize;
                if span.column == column && start >= base && end <= base + span.len as usize {
                    // A named pane shows its title as the secondary label.
                    // All other identities are titles, even for equal fields.
                    let named = row.kind == "pane" && !row.name.is_empty();
                    let field = match span.field {
                        Title if named && row.title == row.name => Name,
                        Name if !named && row.title == row.name => Title,
                        Name if !named => return,
                        Detail
                            if !row.combined
                                && (row.remote_session.is_none()
                                    || (named && row.name != row.title)) =>
                        {
                            return
                        }
                        other => other,
                    };
                    let offset = span.destination as usize;
                    self.hits
                        .push((field, offset + start - base, offset + end - base));
                    break;
                }
            }
        };
        if text.is_ascii() {
            for &idx in &self.indices {
                hit(idx as usize, idx as usize + 1);
            }
        } else {
            // Utf32String stores just the leading scalar of each extended
            // grapheme. Keep every combining mark, skin tone and ZWJ intact.
            let mut wanted = self.indices.iter();
            let mut next = wanted.next();
            for (i, (start, cluster)) in text.grapheme_indices(true).enumerate() {
                if next == Some(&(i as u32)) {
                    hit(start, start + cluster.len());
                    next = wanted.next();
                    if next.is_none() {
                        break;
                    }
                }
            }
        }
        self.hits.sort_unstable();
        let mut remaining = self.hits.as_slice();
        while let Some(&(field, _, _)) = remaining.first() {
            let (hits, rest) = remaining.split_at(remaining.partition_point(|h| h.0 == field));
            remaining = rest;
            // Literal paths are indexed before escaping control characters.
            // Escaping can change offsets, so account for it during conversion.
            let source = match field {
                Title => &row.title,
                Name => &row.name,
                Detail => &row.detail,
                Subtitle => &row.subtitle,
                Path => &row.path,
                Hidden => continue,
            };
            let ranges = ranges(
                source,
                field == Path,
                column == SearchField::All && row.kind != "directory",
                hits,
            );
            if !ranges.is_empty() {
                value["matches"][field.key()] = json!(ranges);
            }
        }
    }
}

// Coalesce adjacent letters, including duplicate hits in a collapsed tab.
// Each pair is an NSRange (location, length) in the original UI field.
fn ranges(text: &str, path: bool, cleaned: bool, hits: &[(Field, usize, usize)]) -> Vec<usize> {
    // Walk the original string once. All may have replaced controls with
    // spaces while Paths indexes literal bytes. Both show escaped paths.
    let mut chars = text.chars();
    let (mut bytes, mut units) = (0, 0);
    let mut position = |target| {
        while bytes < target {
            let ch = chars.next()?;
            bytes += if cleaned && ch.is_control() {
                1
            } else {
                ch.len_utf8()
            };
            units += if path && ch.is_control() {
                ch.escape_default().count()
            } else {
                ch.len_utf16()
            };
        }
        (bytes == target).then_some(units)
    };
    let mut result = Vec::new();
    let mut previous_end = None;
    for &(_, start, end) in hits {
        let Some(location) = position(start) else {
            continue;
        };
        let Some(limit) = position(end) else { continue };
        if previous_end == Some(location) {
            *result.last_mut().unwrap() += limit - location;
        } else {
            result.extend([location, limit - location]);
        }
        previous_end = Some(limit);
    }
    result
}
