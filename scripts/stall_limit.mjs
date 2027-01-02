// A page check's time limit: it ends the check when nothing new was printed for `seconds`, not when the whole check took
// that long. A runner that is twice as slow prints the same lines later; a page that hangs prints no more.
// usage: stallLimit('host_check', timeoutS, () => done(1));
export function stallLimit(name, seconds, stop) {
  const print = console.log;
  let timer;
  const arm = () => { clearTimeout(timer); timer = setTimeout(() => { print(`${name}: timed out, no new line for ${seconds} s`); stop(); }, Number(seconds) * 1000); };
  console.log = (...args) => { print(...args); arm(); };
  arm();
}
