import { getDocument, GlobalWorkerOptions } from "pdfjs-dist/legacy/build/pdf.mjs"
import workerUrl from "pdfjs-dist/legacy/build/pdf.worker.min.mjs?url"
import { useEffect, useRef, useState } from "react"
import { t } from "./i18n"

/**
 * A PDF drawn by pdf.js, every page in one scrolling column. Used where the
 * browser's own viewer cannot show a PDF in a frame: Safari on an iPhone or
 * iPad draws the first page only and does not scroll (see `View` in
 * Canvas.tsx). Loaded on demand, so the library costs nothing until a PDF is
 * opened there.
 *
 * iOS caps the memory all canvases may hold, so only the pages on screen and
 * a screen either side are drawn; a page scrolled away gives its canvas back.
 * The pages are plain DOM built here, outside React: a pinch moves them every
 * frame.
 *
 * Fonts a PDF names without embedding (CJK ones, the standard 14) and the
 * image decoders come from `/vendor/pdfjs/`; see tools/vendor.mjs.
 */

GlobalWorkerOptions.workerSrc = workerUrl

const ASSETS = "/vendor/pdfjs/"
// One canvas, in pixels. iOS refuses a canvas past 16.7M; well under it, so
// the handful alive at once stay inside the total it allows.
const MAX_AREA = 5_000_000
const MAX_ZOOM = 5
// The legacy build's types are loose about what `render` rejects with.
const cancelled = (e: unknown) => (e as { name?: string })?.name === "RenderingCancelledException"

type Slot = {
  el: HTMLDivElement
  near: boolean
  canvas: HTMLCanvasElement | null
  // The CSS width the canvas was drawn for.
  drawn: number
  task: { cancel: () => void } | null
}

export default function PdfView({ src }: { src: string }) {
  const scroller = useRef<HTMLDivElement>(null)
  const sheet = useRef<HTMLDivElement>(null)
  const [error, setError] = useState<string | null>(null)
  const [count, setCount] = useState(0)
  const [page, setPage] = useState(1)

  useEffect(() => {
    const el = scroller.current!
    const pages = sheet.current!
    let dead = false
    const undo: (() => void)[] = []
    const loading = getDocument({
      url: src,
      cMapUrl: ASSETS + "cmaps/",
      standardFontDataUrl: ASSETS + "standard_fonts/",
      wasmUrl: ASSETS + "wasm/",
      iccUrl: ASSETS + "iccs/",
    })

    loading.promise
      .then(async (doc) => {
        const first = await doc.getPage(1)
        if (dead) return
        const box = first.getViewport({ scale: 1 })
        const slots: Slot[] = []
        for (let i = 0; i < doc.numPages; i++) {
          const div = document.createElement("div")
          div.className = "pdf-page"
          // Until a page is read it is taken to be the first one's shape.
          div.style.aspectRatio = `${box.width} / ${box.height}`
          div.dataset.page = String(i)
          pages.appendChild(div)
          slots.push({ el: div, near: false, canvas: null, drawn: 0, task: null })
        }
        undo.push(() => pages.replaceChildren())
        setCount(doc.numPages)

        const drop = (slot: Slot) => {
          slot.task?.cancel()
          slot.task = null
          if (slot.canvas) {
            // Zeroing it is what hands the memory back on iOS.
            slot.canvas.width = slot.canvas.height = 0
            slot.canvas.remove()
            slot.canvas = null
          }
          slot.drawn = 0
        }

        const draw = async (slot: Slot, index: number) => {
          const width = slot.el.clientWidth
          if (!width || Math.abs(width - slot.drawn) < 1) return
          slot.task?.cancel()
          slot.drawn = width
          try {
            const pdfPage = await doc.getPage(index + 1)
            if (dead || !slot.near) return
            const unit = pdfPage.getViewport({ scale: 1 })
            slot.el.style.aspectRatio = `${unit.width} / ${unit.height}`
            let scale = (width * Math.min(window.devicePixelRatio || 1, 3)) / unit.width
            const area = unit.width * unit.height * scale * scale
            if (area > MAX_AREA) scale *= Math.sqrt(MAX_AREA / area)
            const viewport = pdfPage.getViewport({ scale })
            const canvas = document.createElement("canvas")
            canvas.width = Math.floor(viewport.width)
            canvas.height = Math.floor(viewport.height)
            const task = pdfPage.render({ canvas, viewport })
            slot.task = task
            await task.promise
            if (slot.task !== task) {
              canvas.width = canvas.height = 0
              return
            }
            slot.task = null
            // The old drawing stays up until the new one is ready, so a zoom
            // sharpens in place rather than flashing white.
            const old = slot.canvas
            slot.canvas = canvas
            slot.el.replaceChildren(canvas)
            if (old) old.width = old.height = 0
          } catch (e) {
            if (cancelled(e) || dead) return
            slot.drawn = 0
            slot.el.textContent = t("could not load: {error}", { error: (e as Error).message })
          }
        }

        const refresh = () => slots.forEach((slot, i) => slot.near && draw(slot, i))
        let settle = 0
        const refreshSoon = () => {
          clearTimeout(settle)
          settle = window.setTimeout(refresh, 200)
        }
        undo.push(() => clearTimeout(settle), () => slots.forEach(drop))

        const seen = new IntersectionObserver(
          (entries) => {
            for (const entry of entries) {
              const i = Number((entry.target as HTMLElement).dataset.page)
              const slot = slots[i]
              slot.near = entry.isIntersecting
              if (slot.near) draw(slot, i)
              else drop(slot)
            }
          },
          { root: el, rootMargin: "100% 0px" },
        )
        slots.forEach((slot) => seen.observe(slot.el))
        undo.push(() => seen.disconnect())

        // The pane resized, or the phone turned.
        const resized = new ResizeObserver(refreshSoon)
        resized.observe(el)
        undo.push(() => resized.disconnect())

        // The page number: whichever page lies across the middle of the view.
        let frame = 0
        const onScroll = () => {
          if (frame) return
          frame = requestAnimationFrame(() => {
            frame = 0
            const mid = el.scrollTop + el.clientHeight / 2
            let lo = 0
            let hi = slots.length - 1
            while (lo < hi) {
              const m = (lo + hi) >> 1
              if (slots[m].el.offsetTop + slots[m].el.offsetHeight < mid) lo = m + 1
              else hi = m
            }
            // Short pages: the last one may never reach the middle.
            const end = el.scrollTop + el.clientHeight >= el.scrollHeight - 2
            setPage(end ? slots.length : lo + 1)
          })
        }
        el.addEventListener("scroll", onScroll, { passive: true })
        undo.push(() => el.removeEventListener("scroll", onScroll), () => cancelAnimationFrame(frame))

        // Zoom: the column widens and the canvases stretch with it at once;
        // they are redrawn sharp when the fingers stop. (x, y) is the point in
        // the view that stays put.
        let zoom = 1
        const setZoom = (next: number, x: number, y: number) => {
          next = Math.min(MAX_ZOOM, Math.max(1, next))
          if (next === zoom) return
          const fx = (el.scrollLeft + x) / zoom
          const fy = (el.scrollTop + y) / zoom
          zoom = next
          pages.style.width = `${zoom * 100}%`
          el.scrollLeft = fx * zoom - x
          el.scrollTop = fy * zoom - y
          refreshSoon()
        }

        let pinch: { gap: number; zoom: number } | null = null
        let lastTap = { at: 0, x: 0, y: 0 }
        const gap = (e: TouchEvent) =>
          Math.hypot(e.touches[0].clientX - e.touches[1].clientX, e.touches[0].clientY - e.touches[1].clientY)
        const onStart = (e: TouchEvent) => {
          pinch = e.touches.length === 2 ? { gap: gap(e) || 1, zoom } : null
        }
        const onMove = (e: TouchEvent) => {
          if (!pinch || e.touches.length !== 2) return
          // Ours, not the browser's zoom of the whole app.
          e.preventDefault()
          const rect = el.getBoundingClientRect()
          setZoom(
            (pinch.zoom * gap(e)) / pinch.gap,
            (e.touches[0].clientX + e.touches[1].clientX) / 2 - rect.left,
            (e.touches[0].clientY + e.touches[1].clientY) / 2 - rect.top,
          )
        }
        const onEnd = (e: TouchEvent) => {
          if (pinch) {
            if (e.touches.length < 2) pinch = null
            lastTap.at = 0
            return
          }
          if (e.touches.length || e.changedTouches.length !== 1) return
          // A double tap: in to 2×, or back out to the page's width.
          const touch = e.changedTouches[0]
          const now = e.timeStamp
          const again =
            now - lastTap.at < 300 && Math.hypot(touch.clientX - lastTap.x, touch.clientY - lastTap.y) < 30
          lastTap = { at: again ? 0 : now, x: touch.clientX, y: touch.clientY }
          if (!again) return
          e.preventDefault()
          const rect = el.getBoundingClientRect()
          setZoom(zoom > 1 ? 1 : 2, touch.clientX - rect.left, touch.clientY - rect.top)
        }
        // Safari's own pinch events; stopping them keeps the app from zooming.
        const stop = (e: Event) => e.preventDefault()
        el.addEventListener("touchstart", onStart, { passive: true })
        el.addEventListener("touchmove", onMove, { passive: false })
        el.addEventListener("touchend", onEnd, { passive: false })
        el.addEventListener("touchcancel", onStart, { passive: true })
        el.addEventListener("gesturestart", stop)
        el.addEventListener("gesturechange", stop)
        undo.push(() => {
          el.removeEventListener("touchstart", onStart)
          el.removeEventListener("touchmove", onMove)
          el.removeEventListener("touchend", onEnd)
          el.removeEventListener("touchcancel", onStart)
          el.removeEventListener("gesturestart", stop)
          el.removeEventListener("gesturechange", stop)
          pages.style.width = ""
        })
      })
      .catch((e: Error) => {
        if (!dead) setError(t("could not load: {error}", { error: e.message }))
      })

    return () => {
      dead = true
      undo.forEach((f) => f())
      loading.destroy()
    }
  }, [src])

  return (
    <div className="canvas-pdf">
      <div className="pdf-scroll" ref={scroller}>
        {error ? (
          <div className="canvas-note failed">{error}</div>
        ) : (
          !count && <div className="canvas-note">{t("loading…")}</div>
        )}
        <div className="pdf-pages" ref={sheet} />
      </div>
      {count > 0 && (
        <div className="pdf-count">
          {page} / {count}
        </div>
      )}
    </div>
  )
}
