export const historyRetentionDays = 30;

export interface Query {
    query<T = Record<string, unknown>>(sql: string, values?: unknown[]): Promise<{ rows: T[] }>;
}
export interface Database extends Query {
    transaction<T>(body: (tx: Query) => Promise<T>): Promise<T>;
}
export async function one<T>(db: Query, sql: string, values: unknown[] = []): Promise<T | undefined> {
    return (await db.query<T>(sql, values)).rows[0];
}
