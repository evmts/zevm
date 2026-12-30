// Synthetic input only. Run with Node to print a complete single-workload file.
import { realpathSync } from 'node:fs';
import { pathToFileURL } from 'node:url';

export function example() {
  const plan = {baseline:'reference', candidate:'trial', noisePct:1, pairs:2,
    guestIds:['one','two','three','four','five','six'],
    limits:{p99_ms:3,rss_mib:5,written_mib:5,cpu_s:5,drain_ms:5,misses:0},
    spikePct:25, hardware:'4-vcpu-linux-class-1', config:'equal-cache-durable', fixture:'held-out-01',
    window:'1001-11000', oracle:'expected-block-digest'};
  const guests = plan.guestIds.map(id => {
    const pairs = ['AB','BA'].map(order => {
      function run(arm,value) {
        return {work:1000,build:plan[arm],value,fixture:plan.fixture,config:plan.config,
          window:plan.window,hardware:plan.hardware,oracle:plan.oracle,
          correct:true,durable:true,complete:true,errors:0,dropped:0,
          cost:{p99_ms:100,rss_mib:2000,written_mib:500,cpu_s:80,drain_ms:100,misses:0},
          schedule:'schedule-1', artifact:[id,order,arm].join('/')};
      }
      return {order,A:run('baseline',500),B:run('candidate',525)};
    });
    return {id,pairs};
  });
  return {synthetic:true,schema:1,id:'warm-import',metric:'mgas_s',plan,guests};
}

if (process.argv[1] && import.meta.url === pathToFileURL(realpathSync(process.argv[1])).href) {
  console.log(JSON.stringify(example(),null,2));
}
