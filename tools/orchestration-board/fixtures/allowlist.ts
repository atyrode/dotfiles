/** What a synthetic state may repeat verbatim from a real one (and what it may link to). Shared by the synthesizer and the check. */

/** The only places a fixture may link to. */
export const REPO_URL = "https://github.com/tyrode-dev/myParcelle";
export const ALLOWED_URLS: RegExp[] = [
  /^https:\/\/github\.com\/tyrode-dev\/myParcelle\/(pull|issues)\/\d+$/,
  /^https:\/\/github\.com\/tyrode-dev\/myParcelle\/releases\/tag\/release-\d{4}-\d{2}-\d{2}$/,
  /^https:\/\/github\.com\/tyrode-dev\/myParcelle\/actions\/runs\/\d+$/,
  /^https:\/\/github\.com\/tyrode-dev\/myParcelle\/commit\/[0-9a-f]{40}$/,
  /^https:\/\/github\.com\/tyrode-dev\/myParcelle\/tree\/ci\/main-full-green$/,
];

/** Long strings that are vocabulary, ids or collector templates rather than free text. */
export const ALLOWED_LONG: RegExp[] = [
  /^tyrode-dev\/myParcelle$/,
  ...ALLOWED_URLS,
  /^no update for \d+ h \(limit \d+ h for an? (issue|pr)\)$/,
  /^[a-z]+ manifest lists #\d+ as \w+; GitHub says \w+$/,
];

/** Short refs and enum-like values that carry no text. */
export const KEEP_VALUES: RegExp[] = [
  /^[a-z-]+:#\d+$/,
  /^#\d+$/,
  /^held until #\d+$/,
  /^\d{1,2}:\d{2} UTC$/,
  /^\d{1,2} [A-Z][a-z]{2}$/,
  /^View ticket$/,
  ...ALLOWED_LONG.slice(2),
];
