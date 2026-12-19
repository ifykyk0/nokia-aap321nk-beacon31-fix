(() => {
  const video = document.createElement("video");
  video.id = "ambient-loop";
  video.setAttribute("aria-hidden", "true");
  video.muted = video.defaultMuted = video.autoplay = video.loop = video.playsInline = true;
  video.disablePictureInPicture = true;
  video.poster = "ambient/hands.png";
  const sync = () => {
    const login = document.querySelector("app-login .login");
    if (login && video.parentNode !== login) {
      login.prepend(video);
      video.src = "ambient/loop.mp4";
      video.play().catch(() => {});
    } else if (!login && video.parentNode) {
      video.pause();
      video.remove();
      video.removeAttribute("src");
      video.load();
    }
  };
  new MutationObserver(sync).observe(document.querySelector("app-root"), {
    childList: true, subtree: true
  });
  sync();
})();
