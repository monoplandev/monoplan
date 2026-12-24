// What a row says about attachments (`spec/attachments.md`): a size in
// the notes and on the Files page.

/** A file size for a row: bytes, KB, MB or GB (1024s), at most one decimal. */
export function formatFileSize(bytes: number, locale: string): string {
  const fmt = (n: number, digits: number): string =>
    new Intl.NumberFormat(locale, { maximumFractionDigits: digits }).format(n);
  if (bytes < 1024) return `${fmt(bytes, 0)} B`;
  if (bytes < 1024 * 1024) return `${fmt(bytes / 1024, 0)} KB`;
  if (bytes < 1024 * 1024 * 1024) return `${fmt(bytes / (1024 * 1024), 1)} MB`;
  return `${fmt(bytes / (1024 * 1024 * 1024), 1)} GB`;
}
