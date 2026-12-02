/**
 * Where the working day stands, for a theme to draw as a game's gauges: two
 * numbers from 1 (full) down to 0.1, on `<html>` as `--workday-energy` and
 * `--workday-food`, by this device's clock and updated each minute.
 *
 * The day is 9:00 to 17:30 with lunch from 12:00 to 13:00. Energy runs down
 * across the whole working day. Food runs down through the morning, comes
 * back over lunch, and runs down again through the afternoon. Outside working
 * hours both are full. Every day alike; a theme that draws neither ignores them.
 */

const H = (h: number, m = 0) => h + m / 60
const START = H(9)
const LUNCH = H(12)
const BACK = H(13)
const END = H(17, 30)
const LOW = 0.1

// From 1 at `from` down to LOW at `to`.
const drain = (t: number, from: number, to: number) => 1 - ((t - from) / (to - from)) * (1 - LOW)

export function workday(t: number): { energy: number; food: number } {
  if (t < START || t >= END) return { energy: 1, food: 1 }
  const energy = drain(t, START, END)
  const food =
    t < LUNCH ? drain(t, START, LUNCH) : t < BACK ? LOW + ((t - LUNCH) / (BACK - LUNCH)) * (1 - LOW) : drain(t, BACK, END)
  return { energy, food }
}

function apply() {
  const now = new Date()
  const { energy, food } = workday(now.getHours() + now.getMinutes() / 60)
  const root = document.documentElement.style
  root.setProperty("--workday-energy", energy.toFixed(3))
  root.setProperty("--workday-food", food.toFixed(3))
}

apply()
setInterval(apply, 60_000)
document.addEventListener("visibilitychange", () => {
  if (!document.hidden) apply()
})
