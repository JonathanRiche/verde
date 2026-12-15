export const day = 86400000
export const iso = (ms: number) => new Date(ms).toISOString().slice(0, 19) + 'Z'
export function remaining(ms: number) {
  const minutes = Math.ceil((ms - Date.now()) / 60000)
  return minutes > 60 ? Math.ceil(minutes / 60) + 'h' : Math.max(1, minutes) + 'm'
}
