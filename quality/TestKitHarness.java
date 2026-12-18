import org.gradle.testkit.runner.BuildResult;
import org.gradle.testkit.runner.BuildTask;
import org.gradle.testkit.runner.GradleRunner;
import org.gradle.testkit.runner.UnexpectedBuildFailure;
import org.gradle.testkit.runner.UnexpectedBuildSuccess;
import java.io.File;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;

public class TestKitHarness {
    public static void main(String[] args) {
        try {
            File project = new File(args[0]);
            File testkit = new File(args[1]);
            boolean expectedFailure = Boolean.parseBoolean(args[2]);
            List<String> options = new ArrayList<>(Arrays.asList(Arrays.copyOfRange(args, 3, args.length)));
            options.addAll(List.of("--offline", "--max-workers=1", "--no-watch-fs", "--console=plain",
                "-Dorg.gradle.jvmargs=-Xmx384m -XX:MaxMetaspaceSize=256m -XX:ActiveProcessorCount=1 -Dorg.gradle.native=false",
                "-Dorg.gradle.java.installations.auto-download=false"));
            GradleRunner runner = GradleRunner.create().withGradleInstallation(new File("/opt/gradle"))
                .withProjectDir(project).withTestKitDir(testkit).withArguments(options);
            BuildResult result;
            try {
                result = expectedFailure ? runner.buildAndFail() : runner.build();
            } catch (UnexpectedBuildFailure | UnexpectedBuildSuccess e) {
                System.exit(10);
                return;
            }
            Path report = testkit.toPath().resolve("trusted-result.txt");
            StringBuilder sb = new StringBuilder();
            for (BuildTask task : result.getTasks()) {
                sb.append(task.getPath()).append('\t').append(task.getOutcome()).append('\n');
            }
            Files.writeString(report, sb.toString(), StandardCharsets.UTF_8);
            Files.writeString(testkit.toPath().resolve("trusted-output.txt"), result.getOutput(), StandardCharsets.UTF_8);
        } catch (Throwable e) {
            System.err.println(e.getClass().getName() + ": " + e.getMessage());
            System.exit(11);
        }
    }
}
