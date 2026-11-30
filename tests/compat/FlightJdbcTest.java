// flight-sql spec, Client compatibility, scenario "Flight SQL JDBC".
// Run by scripts/compat.sh:
//   java --add-opens=java.base/java.nio=ALL-UNNAMED -cp <flight-sql-jdbc-driver.jar> \
//     FlightJdbcTest.java <port> <password>

import java.math.BigDecimal;
import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Statement;

public class FlightJdbcTest {
    static void check(boolean ok, String what) {
        if (!ok) {
            throw new AssertionError(what);
        }
    }

    public static void main(String[] args) throws Exception {
        String url = "jdbc:arrow-flight-sql://127.0.0.1:" + args[0]
            + "/?useEncryption=false&user=scratchdb&password=" + args[1];
        try (Connection conn = DriverManager.getConnection(url)) {
            try (Statement st = conn.createStatement()) {
                st.execute("CREATE TABLE p (id INTEGER, name VARCHAR)");
            }
            try (PreparedStatement ps = conn.prepareStatement("INSERT INTO p VALUES (?, ?)")) {
                ps.setInt(1, 1);
                ps.setString(2, "alice");
                int count = ps.executeUpdate();
                check(count == 1, "executeUpdate " + count);
            }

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
            try (Statement st = conn.createStatement()) {
                st.executeQuery("SELECT foo");
                throw new AssertionError("SELECT foo did not fail");
            } catch (SQLException e) {
                String message = String.valueOf(e.getMessage());
                for (Throwable c = e.getCause(); c != null; c = c.getCause()) {
                    message += " / " + c.getMessage();
                }
                check(message.contains("Error [binding]:"), "message " + message);
            }
        }
        System.out.println("flight jdbc: ok");
    }
}
