#!/bin/sh
# us-east-1 に公開 HTTP の動作確認用 ECS 環境を作成する。
set -eu

region=us-east-1
stack_name=${STACK_NAME:-ecs-web-demo}
export AWS_PAGER=""

command -v aws >/dev/null || { echo 'AWS CLI が必要です。' >&2; exit 1; }
command -v curl >/dev/null || { echo 'curl が必要です。' >&2; exit 1; }

template=$(mktemp)
trap 'rm -f "$template"' EXIT
trap 'exit 1' HUP INT TERM

cat > "$template" <<'TEMPLATE'
AWSTemplateFormatVersion: '2010-09-09'
Description: Public HTTP demo on ECS Fargate
Resources:
  Vpc:
    Type: AWS::EC2::VPC
    Properties:
      CidrBlock: 10.42.0.0/16
      EnableDnsSupport: true
      EnableDnsHostnames: true
  Gateway:
    Type: AWS::EC2::InternetGateway
  GatewayAttachment:
    Type: AWS::EC2::VPCGatewayAttachment
    Properties:
      VpcId: !Ref Vpc
      InternetGatewayId: !Ref Gateway
  PublicSubnetA:
    Type: AWS::EC2::Subnet
    Properties:
      VpcId: !Ref Vpc
      CidrBlock: 10.42.1.0/24
      AvailabilityZone: !Select [0, !GetAZs '']
  PublicSubnetB:
    Type: AWS::EC2::Subnet
    Properties:
      VpcId: !Ref Vpc
      CidrBlock: 10.42.2.0/24
      AvailabilityZone: !Select [1, !GetAZs '']
  PublicRoutes:
    Type: AWS::EC2::RouteTable
    Properties:
      VpcId: !Ref Vpc
  InternetRoute:
    Type: AWS::EC2::Route
    DependsOn: GatewayAttachment
    Properties:
      RouteTableId: !Ref PublicRoutes
      DestinationCidrBlock: 0.0.0.0/0
      GatewayId: !Ref Gateway
  RouteAssociationA:
    Type: AWS::EC2::SubnetRouteTableAssociation
    Properties:
      SubnetId: !Ref PublicSubnetA
      RouteTableId: !Ref PublicRoutes
  RouteAssociationB:
    Type: AWS::EC2::SubnetRouteTableAssociation
    Properties:
      SubnetId: !Ref PublicSubnetB
      RouteTableId: !Ref PublicRoutes

  TaskGroup:
    Type: AWS::EC2::SecurityGroup
    Properties:
      GroupDescription: Fargate web tasks
      VpcId: !Ref Vpc
      SecurityGroupEgress:
        - IpProtocol: tcp
          FromPort: 443
          ToPort: 443
          CidrIp: 0.0.0.0/0
  AlbGroup:
    Type: AWS::EC2::SecurityGroup
    Properties:
      GroupDescription: Public HTTP listener
      VpcId: !Ref Vpc
      SecurityGroupIngress:
        - IpProtocol: tcp
          FromPort: 80
          ToPort: 80
          CidrIp: 0.0.0.0/0
      SecurityGroupEgress:
        - IpProtocol: tcp
          FromPort: 80
          ToPort: 80
          DestinationSecurityGroupId: !GetAtt TaskGroup.GroupId
  AllowAlbToTask:
    Type: AWS::EC2::SecurityGroupIngress
    Properties:
      GroupId: !GetAtt TaskGroup.GroupId
      IpProtocol: tcp
      FromPort: 80
      ToPort: 80
      SourceSecurityGroupId: !GetAtt AlbGroup.GroupId

  Alb:
    Type: AWS::ElasticLoadBalancingV2::LoadBalancer
    DependsOn: [InternetRoute, RouteAssociationA, RouteAssociationB]
    Properties:
      Type: application
      Scheme: internet-facing
      Subnets: [!Ref PublicSubnetA, !Ref PublicSubnetB]
      SecurityGroups: [!GetAtt AlbGroup.GroupId]
  WebTargets:
    Type: AWS::ElasticLoadBalancingV2::TargetGroup
    Properties:
      VpcId: !Ref Vpc
      TargetType: ip
      Protocol: HTTP
      Port: 80
      HealthCheckPath: /
  HttpListener:
    Type: AWS::ElasticLoadBalancingV2::Listener
    Properties:
      LoadBalancerArn: !Ref Alb
      Port: 80
      Protocol: HTTP
      DefaultActions:
        - Type: forward
          TargetGroupArn: !Ref WebTargets

  Cluster:
    Type: AWS::ECS::Cluster
  WebTask:
    Type: AWS::ECS::TaskDefinition
    Properties:
      RequiresCompatibilities: [FARGATE]
      NetworkMode: awsvpc
      Cpu: '256'
      Memory: '512'
      ContainerDefinitions:
        - Name: web
          Image: public.ecr.aws/docker/library/nginx:stable-alpine
          Essential: true
          PortMappings:
            - ContainerPort: 80
              Protocol: tcp
  Service:
    Type: AWS::ECS::Service
    DependsOn: [HttpListener, AllowAlbToTask]
    Properties:
      Cluster: !Ref Cluster
      LaunchType: FARGATE
      DesiredCount: 1
      TaskDefinition: !Ref WebTask
      DeploymentConfiguration:
        DeploymentCircuitBreaker:
          Enable: true
          Rollback: true
      NetworkConfiguration:
        AwsvpcConfiguration:
          AssignPublicIp: ENABLED
          Subnets: [!Ref PublicSubnetA, !Ref PublicSubnetB]
          SecurityGroups: [!GetAtt TaskGroup.GroupId]
      LoadBalancers:
        - TargetGroupArn: !Ref WebTargets
          ContainerName: web
          ContainerPort: 80

Outputs:
  ClusterName:
    Value: !Ref Cluster
  WebUrl:
    Value: !Sub 'http://${Alb.DNSName}/'
TEMPLATE

aws cloudformation deploy --region "$region" --stack-name "$stack_name" \
    --template-file "$template" --no-fail-on-empty-changeset

url=$(aws cloudformation describe-stacks --region "$region" --stack-name "$stack_name" \
    --query "Stacks[0].Outputs[?OutputKey=='WebUrl'].OutputValue | [0]" --output text)
printf 'ALB URL: %s\n' "$url"

# 作成直後は ALB の DNS やターゲットが利用可能になるまで少し待つ。
attempt=1
while [ "$attempt" -le 30 ]; do
    if [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$url")" = 200 ]; then
        printf 'HTTP 200 を確認しました。ブラウザで %s を開けます。\n' "$url"
        exit 0
    fi
    attempt=$((attempt + 1))
    sleep 5
done
echo 'スタックは作成されましたが、ALB 経由の HTTP 200 を確認できませんでした。ターゲットのヘルス状態を確認してください。' >&2
exit 1
