import Foundation

/// Sample canvas app for `-JarvisRichDemo` (screenshots) and the self test.
enum DemoApps {
    static let habitTracker = """
    <!doctype html>
    <html>
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
    <title>Habits</title>
    <style>
      :root { color-scheme: light dark; --accent: #2f9467; --card: rgba(127,127,127,.12); font-family: -apple-system, system-ui, sans-serif; }
      body { margin: 0; padding: calc(env(safe-area-inset-top) + 16px) 18px 120px; }
      h1 { font-size: 30px; margin: 0 0 4px; }
      .sub { opacity: .6; margin: 0 0 20px; }
      .habit { display: flex; align-items: center; gap: 14px; background: var(--card); border-radius: 18px; padding: 14px 16px; margin-bottom: 12px; }
      .habit .name { flex: 1; font-weight: 600; font-size: 17px; }
      .streak { font-size: 13px; opacity: .65; font-weight: 500; }
      .days { display: flex; gap: 6px; }
      .day { width: 30px; height: 30px; border-radius: 9px; border: 0; background: rgba(127,127,127,.18); }
      .day.on { background: var(--accent); }
      form { display: flex; gap: 8px; margin-top: 18px; }
      input { flex: 1; font: inherit; padding: 12px 14px; border-radius: 14px; border: 1px solid rgba(127,127,127,.3); background: transparent; }
      button.add { font: inherit; font-weight: 600; padding: 0 18px; border: 0; border-radius: 14px; background: var(--accent); color: #fff; }
    </style>
    </head>
    <body>
    <h1>Habits</h1>
    <p class="sub">Tap a day to check it off.</p>
    <div id="list"></div>
    <form id="add"><input id="name" placeholder="New habit" autocomplete="off"><button class="add">Add</button></form>
    <script>
      const key = 'habits.v1';
      let habits = JSON.parse(localStorage.getItem(key) || 'null') || [
        { name: 'Walk 8,000 steps', days: [1,1,0,1,1,1,0] },
        { name: 'Read 20 minutes', days: [1,0,1,1,0,1,1] },
        { name: 'No phone after 10', days: [0,1,1,0,1,0,0] }
      ];
      const save = () => localStorage.setItem(key, JSON.stringify(habits));
      function streak(days) { let n = 0; for (let i = days.length - 1; i >= 0 && days[i]; i--) n++; return n; }
      function render() {
        const list = document.getElementById('list');
        list.innerHTML = '';
        habits.forEach((h, i) => {
          const row = document.createElement('div');
          row.className = 'habit';
          const name = document.createElement('div');
          name.className = 'name';
          name.textContent = h.name;
          const progress = document.createElement('div');
          progress.className = 'streak';
          progress.textContent = streak(h.days) + '-day streak';
          name.appendChild(progress);
          row.appendChild(name);
          const days = document.createElement('div');
          days.className = 'days';
          h.days.slice(-5).forEach((on, j) => {
            const b = document.createElement('button');
            b.className = 'day' + (on ? ' on' : '');
            b.onclick = () => { h.days[h.days.length - 5 + j] = on ? 0 : 1; save(); render(); };
            days.appendChild(b);
          });
          row.appendChild(days);
          list.appendChild(row);
        });
      }
      function addHabit(name) {
        if (!name.trim()) throw Error('Provide a habit name');
        habits.push({ name: name.trim(), days: [0,0,0,0,0,0,0] });
        save();
        render();
        return { added: name.trim() };
      }
      document.getElementById('add').onsubmit = e => {
        e.preventDefault();
        const input = document.getElementById('name');
        if (input.value.trim()) { addHabit(input.value); input.value = ''; }
      };
      document.modelContext?.registerTool({
        name: 'add_habit', description: 'Add a habit to the tracker and save it.',
        inputSchema: {type:'object', properties:{name:{type:'string'}}, required:['name']},
        execute: ({name}) => addHabit(name)
      });
      render();
    </script>
    </body>
    </html>
    """
}
