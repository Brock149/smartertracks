/** @type {import('tailwindcss').Config} */
module.exports = {
  content: [
    "./index.html",
    "./src/**/*.{js,ts,jsx,tsx}",
  ],
  theme: {
    extend: {
      keyframes: {
        'brand-zoom': {
          '0%': { transform: 'scale(0.82)', opacity: '0' },
          '100%': { transform: 'scale(1)', opacity: '1' },
        },
        'brand-name': {
          '0%': { opacity: '0', transform: 'translateY(8px)' },
          '45%': { opacity: '0', transform: 'translateY(8px)' },
          '100%': { opacity: '1', transform: 'translateY(0)' },
        },
        'brand-name-mobile': {
          '0%': { opacity: '0', transform: 'translateY(6px)' },
          '9%': { opacity: '0', transform: 'translateY(6px)' },
          '32%': { opacity: '1', transform: 'translateY(0)' },
          '100%': { opacity: '1', transform: 'translateY(0)' },
        },
      },
      animation: {
        'brand-zoom': 'brand-zoom 0.7s ease-out both',
        'brand-name': 'brand-name 0.9s ease-out both',
        'brand-name-mobile': 'brand-name-mobile 0.9s ease-out both',
      },
    },
  },
  plugins: [],
} 