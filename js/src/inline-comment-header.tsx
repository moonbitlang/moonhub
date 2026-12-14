export function InlineCommentHeader({ avatar, path, side, start, end }: {
  avatar?: string; path: string; side: string; start: number; end: number;
}) {
  const prefix = side === "old" ? "L" : "R";
  return <header title={path}>
    <span className="avatar" aria-hidden="true">{avatar}</span>
    <strong>Add a comment on {start === end ? "line" : "lines"} {prefix}{Math.min(start, end)}{start !== end && <>–{prefix}{Math.max(start, end)}</>}</strong>
  </header>;
}
