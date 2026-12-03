# TableOfContents.jl — Grid-integrated sticky right-hand table of contents
# with deterministic rAF-throttled scroll-spy and View-Transition cleanup.

const _SN_TOC_SCROLLSPY_JS = raw"""<script data-therapy-rerun>(function() {
  'use strict';

  function createController() {
    var activeId = null;
    var rafId = null;
    var clickLockId = null;
    var clickIdleTimer = null;
    var clickMaxTimer = null;
    var items = [];
    var navEl = null;
    var bound = false;

    function getOffset() {
      var header = document.querySelector('.sn-topbar');
      if (header && header.offsetParent !== null) {
        return Math.round(header.getBoundingClientRect().bottom + 28);
      }
      return 96;
    }

    function setActive(id) {
      if (!id || id === activeId) return;
      activeId = id;
      for (var i = 0; i < items.length; i++) {
        var it = items[i];
        var on = it.id === id;
        it.link.classList.toggle('sn-toc-active', on);
        if (on) {
          it.link.setAttribute('aria-current', 'location');
        } else {
          it.link.removeAttribute('aria-current');
        }
      }
    }

    function releaseClickLock() {
      clickLockId = null;
      if (clickIdleTimer !== null) { clearTimeout(clickIdleTimer); clickIdleTimer = null; }
      if (clickMaxTimer !== null) { clearTimeout(clickMaxTimer); clickMaxTimer = null; }
    }

    function armIdleRelease() {
      if (clickIdleTimer !== null) clearTimeout(clickIdleTimer);
      clickIdleTimer = setTimeout(function() {
        releaseClickLock();
        schedule();
      }, 220);
    }

    function computeActive() {
      rafId = null;
      if (!items.length) return;
      if (clickLockId) {
        setActive(clickLockId);
        return;
      }

      var visible = [];
      for (var i = 0; i < items.length; i++) {
        var el = items[i].target;
        if (el && el.isConnected && el.offsetParent !== null) {
          visible.push(items[i]);
        }
      }
      if (!visible.length) return;

      var docHeight = document.documentElement.scrollHeight;
      var atBottom = window.scrollY > 0 && (window.innerHeight + window.scrollY >= docHeight - 8);
      if (atBottom) {
        setActive(visible[visible.length - 1].id);
        return;
      }

      var offset = getOffset();
      var chosen = visible[0].id;
      for (var k = 0; k < visible.length; k++) {
        var top = visible[k].target.getBoundingClientRect().top;
        if (top <= offset) {
          chosen = visible[k].id;
        } else {
          break;
        }
      }
      setActive(chosen);
    }

    function schedule() {
      if (clickLockId) { armIdleRelease(); return; }
      if (rafId !== null) return;
      rafId = window.requestAnimationFrame(computeActive);
    }

    function onScrollEnd() {
      if (clickLockId) { releaseClickLock(); schedule(); }
    }

    function onUserInterrupt() {
      if (clickLockId) { releaseClickLock(); schedule(); }
    }

    function onClick(e) {
      var link = e.target.closest('[data-sn-toc-link]');
      if (!link || !navEl || !navEl.contains(link)) return;
      var id = link.getAttribute('data-sn-toc-link');
      if (!id) return;
      releaseClickLock();
      clickLockId = id;
      setActive(id);
      armIdleRelease();
      clickMaxTimer = setTimeout(function() {
        releaseClickLock();
        schedule();
      }, 2000);
    }

    function onHashChange() {
      var h = window.location.hash ? decodeURIComponent(window.location.hash.slice(1)) : '';
      if (h) {
        for (var i = 0; i < items.length; i++) {
          if (items[i].id === h) { setActive(h); return; }
        }
      }
      schedule();
    }

    function destroy() {
      if (!bound) return;
      bound = false;
      window.removeEventListener('scroll', schedule);
      window.removeEventListener('scrollend', onScrollEnd);
      window.removeEventListener('resize', schedule);
      window.removeEventListener('hashchange', onHashChange);
      window.removeEventListener('wheel', onUserInterrupt);
      window.removeEventListener('touchstart', onUserInterrupt);
      if (navEl) navEl.removeEventListener('click', onClick);
      if (rafId !== null) { window.cancelAnimationFrame(rafId); rafId = null; }
      releaseClickLock();
      items = [];
      navEl = null;
      activeId = null;
    }

    function init() {
      destroy();
      navEl = document.querySelector('[data-sn-toc]');
      if (!navEl) return;
      var links = navEl.querySelectorAll('[data-sn-toc-link]');
      items = [];
      for (var i = 0; i < links.length; i++) {
        var id = links[i].getAttribute('data-sn-toc-link');
        var target = id ? document.getElementById(id) : null;
        if (id && target) items.push({ id: id, link: links[i], target: target });
      }
      if (!items.length) return;
      bound = true;
      window.addEventListener('scroll', schedule, { passive: true });
      window.addEventListener('scrollend', onScrollEnd, { passive: true });
      window.addEventListener('resize', schedule, { passive: true });
      window.addEventListener('hashchange', onHashChange);
      window.addEventListener('wheel', onUserInterrupt, { passive: true });
      window.addEventListener('touchstart', onUserInterrupt, { passive: true });
      navEl.addEventListener('click', onClick);
      computeActive();
    }

    return { init: init, destroy: destroy, update: computeActive };
  }

  if (!window.__snapshotToc) {
    window.__snapshotToc = createController();
    window.addEventListener('therapy:router:before-swap', function() {
      window.__snapshotToc.destroy();
    });
    window.addEventListener('therapy:router:loaded', function() {
      window.__snapshotToc.init();
    });
  }
  window.__snapshotToc.init();
})();</script>"""

function TableOfContents(sections::Vector{Tuple{String, String}})
    Nav(
        Symbol("aria-label") => "On this page",
        Symbol("data-sn-toc") => "",
        :class => "hidden xl:block sticky top-24 self-start max-h-[calc(100vh-7rem)] overflow-y-auto",
        P(:class => "text-[11px] sn-mono uppercase tracking-wider text-base-content/50 mb-2.5 pl-3.5",
            "On This Page"),
        Div(:class => "sn-toc-list space-y-0.5",
            For(sections) do (id, label)
                A(
                    :href => "#$(id)",
                    Symbol("data-sn-toc-link") => id,
                    :class => "sn-toc-link",
                    label,
                )
            end,
        ),
        RawHtml(_SN_TOC_SCROLLSPY_JS),
    )
end

function PageWithTOC(sections::Vector{Tuple{String, String}}, content)
    Div(:class => "xl:grid xl:grid-cols-[minmax(0,1fr)_12.5rem] xl:gap-12",
        Div(:class => "min-w-0", content),
        TableOfContents(sections),
    )
end
