import amqp from 'amqplib';
import { config } from './config.js';
import { pool } from './db.js';

interface PingMessage {
  id: string;
  sentAt?: string;
}

// DB 배선 확인 — MQ_DB_NAME 에 실제로 붙는지 기동 시 한 번만 본다.
// 업무 테이블은 아직 쓰지 않는다 (사용할 테이블이 정해지면 여기서 갈라진다).
await pool.query('SELECT 1');
console.log(`[mq] db reachable (${config.db.database})`);

const connection = await amqp.connect(config.amqpUrl);
// 연결이 끊기면 프로세스를 종료하고 컨테이너 restart 정책에 재시작을 맡긴다
connection.on('close', () => {
  console.error('[mq] connection closed');
  process.exit(1);
});

const channel = await connection.createChannel();
await channel.assertQueue(config.queueName, { durable: true });
await channel.prefetch(config.prefetch);

await channel.consume(config.queueName, async (msg) => {
  if (!msg) return;
  try {
    const ping = JSON.parse(msg.content.toString()) as PingMessage;
    // TODO: 실제 비즈니스 로직
    console.log(`[mq] received ${ping.id}`);
    channel.ack(msg);
  } catch (err) {
    console.error('[mq] failed to process message', err);
    // 재시도 무한루프를 막기 위해 requeue 하지 않음 (필요 시 DLX 구성)
    channel.nack(msg, false, false);
  }
});

console.log(`[mq] consuming queue "${config.queueName}"`);

async function shutdown() {
  connection.removeAllListeners('close');
  await connection.close();
  await pool.end();
  process.exit(0);
}
process.on('SIGTERM', shutdown);
process.on('SIGINT', shutdown);
