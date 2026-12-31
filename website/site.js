const themeButton = document.querySelector('#theme');
const themePicker = document.querySelector('.theme-picker');
const themeOptions = document.querySelector('#theme-options');
const modes = [...themeOptions.querySelectorAll('button')];
const themeColor = document.querySelector('meta[name="theme-color"]');

function refreshTheme() {
  const { mode } = document.documentElement.dataset;
  const selected = modes.find(option => option.dataset.mode === mode);
  modes.forEach(option => option.setAttribute('aria-pressed', String(option === selected)));
  themeButton.querySelector('use').setAttribute('href', selected.querySelector('use').getAttribute('href'));
  themeButton.title = '主题 · ' + selected.textContent.trim();
  themeButton.setAttribute('aria-label', themeButton.title);
  themeColor.content = getComputedStyle(document.documentElement).getPropertyValue('--bg').trim();
}

function showThemes(open) {
  themeOptions.hidden = !open;
  themeButton.setAttribute('aria-expanded', String(open));
  if (open) themeOptions.querySelector('[aria-pressed="true"]').focus();
}

refreshTheme();
themeButton.addEventListener('click', () => showThemes(themeOptions.hidden));
modes.forEach(option => option.addEventListener('click', () => {
  applyTheme(option.dataset.mode);
  refreshTheme();
  try { localStorage.setItem('misatv-theme', option.dataset.mode); } catch {}
  showThemes(false);
  themeButton.focus({ preventScroll: true });
}));
document.addEventListener('click', event => {
  if (!themePicker.contains(event.target)) showThemes(false);
});
document.addEventListener('focusin', event => {
  if (!themePicker.contains(event.target)) showThemes(false);
});
themePicker.addEventListener('keydown', event => {
  if (event.key === 'Escape' && !themeOptions.hidden) {
    showThemes(false);
    themeButton.focus();
  }
});
systemTheme.addEventListener('change', () => {
  if (document.documentElement.dataset.mode === 'system') {
    applyTheme('system');
    refreshTheme();
  }
});
window.addEventListener('storage', event => {
  if (event.key === 'misatv-theme' || event.key === null) {
    applyTheme(event.newValue);
    refreshTheme();
  }
});

const choices = document.querySelector('.choices');
const tabs = [...choices.querySelectorAll('a')];
choices.setAttribute('role', 'tablist');

function selectSystem(system) {
  tabs.forEach(tab => {
    const selected = system === tab.dataset.system;
    tab.setAttribute('aria-selected', String(selected));
    tab.tabIndex = selected ? 0 : -1;
    document.getElementById(tab.dataset.system).hidden = !selected;
  });
}

tabs.forEach((tab, index) => {
  const system = tab.dataset.system;
  const panel = document.getElementById(system);
  tab.id = 'tab-' + system;
  tab.setAttribute('role', 'tab');
  tab.setAttribute('aria-controls', system);
  panel.setAttribute('role', 'tabpanel');
  panel.setAttribute('aria-labelledby', tab.id);
  tab.addEventListener('click', event => {
    event.preventDefault();
    selectSystem(system);
  });
  tab.addEventListener('keydown', event => {
    const target = {
      ArrowLeft: (index + tabs.length - 1) % tabs.length,
      ArrowRight: (index + 1) % tabs.length,
      Home: 0,
      End: tabs.length - 1,
      ' ': index,
    }[event.key];
    if (target === undefined) return;
    event.preventDefault();
    tabs[target].focus();
    selectSystem(tabs[target].dataset.system);
  });
});

const ua = navigator.userAgent;
const initial = /Android TV|GoogleTV|SmartTV/i.test(ua) ? 'tv'
  : /Android/i.test(ua) ? 'android'
  : /Macintosh/i.test(ua) ? 'macos' : 'windows';
selectSystem(initial);
document.querySelectorAll('.platforms a').forEach(link => {
  link.addEventListener('click', () => selectSystem(link.dataset.system));
});

function revealAnchor() {
  const id = location.hash.slice(1);
  const target = document.getElementById(id);
  if (target?.matches('details')) target.open = true;
  if (target?.matches('[role="tabpanel"]')) {
    selectSystem(id);
    document.getElementById('download').scrollIntoView();
  }
}
document.querySelectorAll('.feature').forEach(link => {
  link.addEventListener('click', () => { document.querySelector(link.hash).open = true; });
});
window.addEventListener('hashchange', revealAnchor);
revealAnchor();

const header = document.querySelector('header');
const nav = [...header.querySelectorAll('nav a')];
const sections = nav.map(link => document.querySelector(link.hash));
function markSection() {
  const line = header.offsetHeight + 60;
  const atEnd = scrollY + innerHeight >= document.documentElement.scrollHeight - 2;
  const active = atEnd ? nav.length - 1 : sections.findLastIndex(section => section.getBoundingClientRect().top <= line);
  nav.forEach((link, index) => {
    if (index === active) link.setAttribute('aria-current', 'location');
    else link.removeAttribute('aria-current');
  });
  header.classList.toggle('raised', scrollY > 5);
}
window.addEventListener('scroll', markSection, { passive: true });
window.addEventListener('resize', markSection);
window.addEventListener('load', markSection);
markSection();
