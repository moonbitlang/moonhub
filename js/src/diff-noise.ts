export type DiffNoiseKind = "doc" | "generated";

const DOC_EXTENSIONS = [".md", ".mdx", ".rst", ".adoc", ".asciidoc"];
const DOC_BASENAMES = [
  "readme",
  "changelog",
  "changes",
  "contributing",
  "code_of_conduct",
  "security",
  "license",
  "copying",
  "authors",
  "notice",
];

const GENERATED_BASENAMES = new Set([
  "pkg.generated.mbti",
  "package-lock.json",
  "pnpm-lock.yaml",
  "yarn.lock",
  "bun.lock",
  "bun.lockb",
  "cargo.lock",
  "go.sum",
  "poetry.lock",
  "uv.lock",
  "composer.lock",
  "gemfile.lock",
  "podfile.lock",
  "flake.lock",
]);

const GENERATED_SUFFIXES = [
  ".generated.mbti",
  ".generated.mbt",
  ".generated.ts",
  ".generated.js",
  ".lock",
  ".snap",
  ".min.js",
  ".min.css",
  ".js.map",
  ".css.map",
  ".pb.go",
  ".g.dart",
];

function normalizedLowerPath(path: string): string {
  return path.trim().replaceAll("\\", "/").replace(/^\.\/+/, "").replace(/^\/+/, "").toLowerCase();
}

function basenameOf(lowerPath: string): string {
  const slash = lowerPath.lastIndexOf("/");
  return slash >= 0 ? lowerPath.slice(slash + 1) : lowerPath;
}

export function isGeneratedDiffPath(path: string): boolean {
  const lower = normalizedLowerPath(path);
  if (!lower) return false;
  const base = basenameOf(lower);
  if (GENERATED_BASENAMES.has(base)) return true;
  if (GENERATED_SUFFIXES.some(suffix => base.endsWith(suffix))) return true;
  return lower.includes("/__snapshots__/") || lower.startsWith("__snapshots__/");
}

export function isDocDiffPath(path: string): boolean {
  const lower = normalizedLowerPath(path);
  if (!lower || isGeneratedDiffPath(lower)) return false;
  if (lower.startsWith("docs/") || lower.startsWith("doc/") || lower.includes("/docs/")) {
    return true;
  }
  const base = basenameOf(lower);
  if (DOC_EXTENSIONS.some(ext => base.endsWith(ext))) return true;
  return DOC_BASENAMES.some(name => base === name || base.startsWith(name + "."));
}

export function classifyDiffNoise(
  oldPath?: string | null,
  newPath?: string | null,
): DiffNoiseKind | null {
  const paths = [oldPath, newPath].filter((path): path is string => Boolean(path && path.trim()));
  if (paths.length === 0) return null;
  if (paths.every(isGeneratedDiffPath)) {
    return "generated";
  }
  if (paths.every(isDocDiffPath)) {
    return "doc";
  }
  return null;
}
