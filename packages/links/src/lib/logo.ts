// Verde's mark (hexagonal cube with three nodes), taken from assets/verde-app-icon.svg
// without the background square and re-expressed as one stroked path plus three dots.
// It paints with currentColor, so each surface picks a green with enough contrast
// for its light or dark background. Decorative: callers always show a text label too.
export function logo(className = 'logo') {
  return (
    `<svg class="${className}" viewBox="0 0 310 366" aria-hidden="true" focusable="false">` +
    '<path d="M155 18.46 297.5 100.73v164.54L155 347.54 12.5 265.27V100.73zM12.5 100.73l94.05 54.3M297.5 100.73l-94.05 54.3M155 347.54V236" fill="none" stroke="currentColor" stroke-width="24"/>' +
    '<circle cx="106.55" cy="155.03" r="18" fill="currentColor"/><circle cx="203.45" cy="155.03" r="18" fill="currentColor"/><circle cx="155" cy="236" r="18" fill="currentColor"/>' +
    '</svg>'
  )
}
