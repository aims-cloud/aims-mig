import { log } from './log.js';
import amqp from 'amqplib';
import { config } from './config.js';

type Connection = Awaited<ReturnType<typeof amqp.connect>>;

let connection: Connection | undefined;
let channel: amqp.ConfirmChannel | undefined;

export async function connectMq(): Promise<void> {
  connection = await amqp.connect(config.amqpUrl);
  // 연결이 끊기면 프로세스를 종료하고 컨테이너 restart 정책에 재시작을 맡긴다
  connection.on('close', () => {
    log.error('mq', 'connection closed');
    process.exit(1);
  });
  channel = await connection.createConfirmChannel();
  await channel.assertQueue(config.queueName, { durable: true });
}

export async function publish(message: unknown): Promise<void> {
  if (!channel) throw new Error('MQ channel not initialized');
  channel.sendToQueue(config.queueName, Buffer.from(JSON.stringify(message)), {
    persistent: true,
    contentType: 'application/json',
  });
  await channel.waitForConfirms();
}

export async function closeMq(): Promise<void> {
  connection?.removeAllListeners('close');
  await connection?.close();
}
