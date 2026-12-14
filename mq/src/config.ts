function required(name: string): string {
  const value = process.env[name];
  if (!value) throw new Error(`Missing required env: ${name}`);
  return value;
}

export const config = {
  db: {
    host: required('DB_HOST'),
    port: Number(process.env.DB_PORT ?? 3306),
    user: required('DB_USER'),
    password: required('DB_PASSWORD'),
    database: required('DB_NAME'),
  },
  amqpUrl: required('AMQP_URL'),
  queueName: process.env.QUEUE_NAME ?? 'ping',
  prefetch: Number(process.env.PREFETCH ?? 10),
};
