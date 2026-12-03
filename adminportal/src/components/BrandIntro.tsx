import { useEffect, useState } from 'react'

type BrandIntroProps = {
  onDone: () => void
}

export default function BrandIntro({ onDone }: BrandIntroProps) {
  const [leaving, setLeaving] = useState(false)

  useEffect(() => {
    const visibleFor = 1357
    const fadeFor = 295
    const fadeTimer = window.setTimeout(() => setLeaving(true), visibleFor)
    const doneTimer = window.setTimeout(onDone, visibleFor + fadeFor)
    return () => {
      window.clearTimeout(fadeTimer)
      window.clearTimeout(doneTimer)
    }
  }, [onDone])

  return (
    <div
      className={`fixed inset-0 z-[100] flex flex-col items-center justify-center bg-white px-6 pt-[env(safe-area-inset-top)] pb-[env(safe-area-inset-bottom)] transition-opacity duration-200 ${leaving ? 'opacity-0' : 'opacity-100'}`}
      aria-hidden="true"
    >
      <img
        src="/smarter-tracks-logo.png"
        alt=""
        className="h-24 w-24 object-contain md:h-32 md:w-32 motion-safe:animate-brand-zoom"
      />
      <p className="mt-4 text-center text-3xl font-extrabold tracking-tight text-gray-900 md:text-5xl max-md:motion-safe:animate-brand-name-mobile md:motion-safe:animate-brand-name">
        Smarter Tracks
      </p>
    </div>
  )
}
