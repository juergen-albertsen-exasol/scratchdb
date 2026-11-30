// pg-wire spec, Client compatibility, scenario "JDBC".
// Run by scripts/compat.sh: java -cp <pgjdbc.jar> JdbcTest.java <port> <password>

import java.math.BigDecimal;
import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Statement;

public class JdbcTest {
    static void check(boolean ok, String what) {
        if (!ok) {
            throw new AssertionError(what);
        }
    }

    public static void main(String[] args) throws Exception {
        String url = "jdbc:postgresql://127.0.0.1:" + args[0] + "/scratchdb";
        try (Connection conn = DriverManager.getConnection(url, "scratchdb", args[1])) {
            conn.setAutoCommit(false);
            try (Statement st = conn.createStatement()) {
                st.execute("CREATE TABLE p (id INTEGER, name VARCHAR)");
            }
            try (PreparedStatement ps = conn.prepareStatement("INSERT INTO p VALUES (?, ?)")) {
                ps.setInt(1, 1);
                ps.setString(2, "alice");
                check(ps.executeUpdate() == 1, "executeUpdate");
            }
            conn.commit();

            String sql = "SELECT id, name, CAST(1.5 AS DOUBLE), CAST(1.25 AS DECIMAL(5,2)), true, "
                + "DATE '2024-01-02', TIMESTAMP '2024-01-02 03:04:05', CAST(NULL AS INTEGER) "
                + "FROM p WHERE id = ?";
            try (PreparedStatement ps = conn.prepareStatement(sql)) {
                ps.setInt(1, 1);
                try (ResultSet rs = ps.executeQuery()) {
                    check(rs.next(), "one row");
                    check(rs.getInt(1) == 1, "getInt");
                    check(rs.getString(2).equals("alice"), "getString");
                    check(rs.getDouble(3) == 1.5, "getDouble");
                    check(rs.getBigDecimal(4).compareTo(new BigDecimal("1.25")) == 0, "getBigDecimal");
                    check(rs.getBoolean(5), "getBoolean");
                    check(rs.getDate(6).toString().equals("2024-01-02"), "getDate " + rs.getDate(6));
                    check(rs.getTimestamp(7).toString().equals("2024-01-02 03:04:05.0"),
                        "getTimestamp " + rs.getTimestamp(7));
                    check(rs.getObject(8) == null, "getObject null");
                    check(!rs.next(), "only one row");
                }
            }
            // pgjdbc switches to server-side prepared statements after 5 runs.
            try (PreparedStatement ps = conn.prepareStatement("SELECT name FROM p WHERE id = ?")) {
                for (int i = 0; i < 7; i++) {
                    ps.setInt(1, 1);
                    try (ResultSet rs = ps.executeQuery()) {
                        check(rs.next() && rs.getString(1).equals("alice"), "repeat " + i);
                    }
                }
            }
            try (Statement st = conn.createStatement()) {
                st.executeQuery("SELECT foo");
                throw new AssertionError("SELECT foo did not fail");
            } catch (SQLException e) {
                check("42704".equals(e.getSQLState()), "SQLState " + e.getSQLState());
            }
            conn.rollback();
        }
        System.out.println("jdbc: ok");
    }
}
