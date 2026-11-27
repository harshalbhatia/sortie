const gallery = document.querySelector('[data-gallery]');
const pictures = Array.from(gallery.querySelectorAll('.screen'));
const tabs = gallery.querySelector('.tabs');

function selectScreen(index) {
  for (const [position, picture] of pictures.entries()) {
    const selected = position === index;
    picture.hidden = !selected;
    const tab = tabs.children[position];
    tab.setAttribute('aria-selected', String(selected));
    tab.tabIndex = selected ? 0 : -1;
  }
}

tabs.setAttribute('role', 'tablist');
for (const [index, picture] of pictures.entries()) {
  const button = document.createElement('button');
  button.type = 'button';
  button.textContent = picture.dataset.title;
  button.id = 'tab-' + picture.id;
  button.setAttribute('role', 'tab');
  button.setAttribute('aria-controls', picture.id);
  picture.setAttribute('role', 'tabpanel');
  picture.setAttribute('aria-labelledby', button.id);
  button.addEventListener('click', () => selectScreen(index));
  tabs.append(button);
}
tabs.addEventListener('keydown', event => {
  const index = Array.from(tabs.children).indexOf(event.target);
  if (index < 0) return;
  const last = pictures.length - 1;
  const options = {ArrowLeft: (index + last) % pictures.length, ArrowRight: (index + 1) % pictures.length, Home: 0, End: last};
  if (!Object.hasOwn(options, event.key)) return;
  event.preventDefault();
  const next = options[event.key];
  selectScreen(next);
  tabs.children[next].focus();
});
selectScreen(0);
tabs.hidden = false;
gallery.classList.add('enhanced');

const mast = document.querySelector('.mast');
const hero = document.querySelector('.hero');
if (mast && hero) {
  const update = () => mast.classList.toggle('scrolled', window.scrollY > hero.offsetHeight - 80);
  window.addEventListener('scroll', update, {passive: true});
  update();
}

const viewer = document.querySelector('dialog');
if (typeof viewer.showModal === 'function') {
  const largeImage = viewer.querySelector('.viewer-img');
  const title = viewer.querySelector('#image-title');
  const count = viewer.querySelector('.viewer-count');
  const scroll = viewer.querySelector('.viewer-scroll');
  const links = Array.from(document.querySelectorAll('.capture, .detail-shot'));
  let current = 0;
  const label = link => link.closest('figure')?.dataset.title || link.closest('article').querySelector('h3').textContent;
  function show(index) {
    current = (index + links.length) % links.length;
    const link = links[current];
    largeImage.src = link.href;
    largeImage.alt = link.querySelector('img').alt;
    title.textContent = label(link);
    count.textContent = (current + 1) + ' of ' + links.length;
    scroll.scrollTo(0, 0);
  }
  for (const [index, link] of links.entries()) {
    link.addEventListener('click', event => {
      if (event.ctrlKey || event.metaKey || event.shiftKey || event.altKey) return;
      event.preventDefault();
      show(index);
      viewer.showModal();
    });
  }
  viewer.querySelector('.prev').addEventListener('click', () => show(current - 1));
  viewer.querySelector('.next').addEventListener('click', () => show(current + 1));
  viewer.addEventListener('keydown', event => {
    if (event.key === 'ArrowLeft') show(current - 1);
    else if (event.key === 'ArrowRight') show(current + 1);
  });
  viewer.querySelector('.close').addEventListener('click', () => viewer.close());
  viewer.addEventListener('click', event => {
    if (event.target === viewer || event.target.classList.contains('viewer-stage') || event.target.classList.contains('viewer-scroll')) viewer.close();
  });
}
