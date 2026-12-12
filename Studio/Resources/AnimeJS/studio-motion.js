// Precompute normalized progress for SwiftUI. Anime.js runs without a DOM.
globalThis.studioMotion = Object.fromEntries(
  Object.entries({
    reveal: 'outQuart',
    press: 'outCubic',
    release: 'outBack(1.3)',
    settle: 'inOutSine',
    keyPress: 'outCubic',
    preset: 'inOutCubic',
  }).map(([name, ease]) => {
    const target = { progress: 0 };
    const tween = anime.animate(target, {
      progress: [0, 1],
      ease,
      duration: 1000,
      autoplay: false,
    });
    return [name, Array.from({ length: 101 }, (_, index) => {
      if (index === 0) return 0;
      if (index === 100) return 1;
      tween.seek(index * 10, true);
      return target.progress;
    })];
  }),
);
