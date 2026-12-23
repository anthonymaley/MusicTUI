const players = [...document.querySelectorAll('#players input')];
const panel = document.querySelector('#players');
const diff = document.querySelector('#diff');
const group = document.querySelector('#group');
const table = document.querySelector('table');
const scrollBox = document.querySelector('.scroll');
const rows = [...table.querySelectorAll('.feature')];
const columns = [table.tHead.rows[0], ...rows];
const options = [...group.options].slice(1);

function refresh() {
  const selected = players.filter(input => input.checked);
  const visible = [0, ...selected.map(input => Number(input.value))];
  for (const input of players) input.disabled = input.checked && selected.length === 1;
  panel.querySelector('summary').textContent = 'Choose players (' + selected.length + ')';
  table.style.setProperty('--players',visible.length);
  for (const row of columns) {
    [...row.cells].slice(1).forEach((cell,i) => cell.hidden = !visible.includes(i));
  }
  let count = 0;
  for (const row of rows) {
    const values = visible.map(i => row.cells[i+1].dataset.value).filter(value => value !== '?');
    row.hidden = diff.checked && new Set(values).size < 2;
    if (!row.hidden) count++;
    const note = row.nextElementSibling;
    if (note?.classList.contains('note-row')) {
      note.cells[0].colSpan = visible.length + 1;
      note.hidden = true;
      row.querySelector('button').setAttribute('aria-expanded','false');
    }
  }
  [...table.tBodies].forEach((body,i) => {
    body.rows[0].cells[0].colSpan = visible.length + 1;
    body.hidden = !body.querySelector('.feature:not([hidden])');
    options[i].disabled = body.hidden;
  });
  document.querySelector('#count').textContent = count + ' of ' + rows.length + ' features';
  document.querySelector('#empty').hidden = count !== 0;
  scrollBox.hidden = count === 0;
  scrollBox.scrollTo(0,0);
  updatePaging();
}
if (matchMedia('(max-width: 48rem)').matches) {
  players.forEach((input,i) => input.checked = i === 0);
}
panel.addEventListener('change',refresh);
diff.addEventListener('change',refresh);
document.querySelector('#all').onclick = () => {
  players.forEach(input => input.checked = true);
  refresh();
};
document.querySelector('#done').onclick = () => {
  panel.open = false;
  panel.querySelector('summary').focus();
};
group.onchange = () => {
  if (!group.value) return;
  const target = table.tBodies[Number(group.value)];
  scrollBox.scrollTop += target.getBoundingClientRect().top - table.tHead.rows[0].cells[0].getBoundingClientRect().bottom;
  group.selectedIndex = 0;
  scrollBox.focus({preventScroll:true});
};
document.querySelector('#tools').hidden = false;

// Expand the explanation across the table so it stays readable on small screens.
for (const [i,row] of rows.entries()) {
  const details = row.querySelector('details');
  if (!details) continue;
  const trigger = document.createElement('button');
  trigger.type = 'button';
  trigger.textContent = details.querySelector('summary').textContent;
  const note = document.createElement('tr');
  note.className = 'note-row';
  note.id = 'detail-' + i;
  note.hidden = true;
  const cell = note.insertCell();
  cell.colSpan = row.cells.length;
  cell.append(details.querySelector('div'));
  row.after(note);
  trigger.setAttribute('aria-controls',note.id);
  trigger.setAttribute('aria-expanded','false');
  trigger.onclick = () => {
    note.hidden = !note.hidden;
    trigger.setAttribute('aria-expanded',String(!note.hidden));
    if (!note.hidden) note.scrollIntoView({block:'nearest',inline:'nearest'});
  };
  details.replaceWith(trigger);
}
const paging = document.querySelector('#paging');
const [previous,next] = paging.querySelectorAll('button');
function updatePaging() {
  const max = scrollBox.scrollWidth - scrollBox.clientWidth;
  paging.hidden = max <= 1;
  previous.disabled = scrollBox.scrollLeft < 1;
  next.disabled = scrollBox.scrollLeft >= max - 1;
}
function move(direction) {
  const width = table.tHead.rows[0].cells[1].getBoundingClientRect().width;
  scrollBox.scrollBy(direction * Math.round(width),0);
}
previous.onclick = () => move(-1);
next.onclick = () => move(1);
scrollBox.addEventListener('scroll',updatePaging);
const resize = new ResizeObserver(updatePaging);
resize.observe(scrollBox);
resize.observe(table);
refresh();
