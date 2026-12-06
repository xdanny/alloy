use crate::Position;

pub struct LineIndex<'a> {
    text: &'a str,
    starts: Vec<usize>,
}

impl<'a> LineIndex<'a> {
    pub fn new(text: &'a str) -> Self {
        let starts = std::iter::once(0)
            .chain(text.chars().enumerate().filter_map(|(i, ch)| (ch == '\n').then_some(i + 1)))
            .collect();
        Self { text, starts }
    }

    pub fn position(&self, offset: usize) -> Option<Position> {
        if offset > self.text.len() {
            return None;
        }
        let line = self.starts.partition_point(|start| *start <= offset) - 1;
        let column = self.text[self.starts[line]..offset].chars().count();
        Some(Position { line, column })
    }

    pub fn offset(&self, position: Position) -> Option<usize> {
        let start = *self.starts.get(position.line)?;
        let offset = start.checked_add(position.column)?;
        (offset <= self.text.len()).then_some(offset)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ascii_line_start() {
        let index = LineIndex::new("one\ntwo\n");
        assert_eq!(index.position(4), Some(Position { line: 1, column: 0 }));
    }
}
