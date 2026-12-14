import mysql from 'mysql2/promise';
import { config } from './config.js';

/**
 * dt* 컬럼은 전부 UTC 다(DATETIME(3)). 커넥션마다 time_zone 을 고정하지 않으면
 * 서버 기본 시간대에 따라 UTC_TIMESTAMP() 와 애플리케이션이 넣는 값이 어긋난다.
 * mq_server 쪽 스키마 규약과 같은 전제다.
 */
export const pool = mysql.createPool({
  ...config.db,
  connectionLimit: 10,
  timezone: 'Z',
  dateStrings: false,
});

pool.on('connection', (conn) => {
  conn.query("SET time_zone = '+00:00'");
});
